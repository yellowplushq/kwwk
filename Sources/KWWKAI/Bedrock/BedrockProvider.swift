import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Amazon Bedrock Converse Stream provider. Speaks the `ConverseStream`
/// operation directly over HTTPS + SigV4 + AWS event-stream framing, with no
/// AWS SDK dependency. Only long-term credentials (access key + secret) +
/// optional STS session token are supported here — callers using EC2 IAM
/// roles should fetch creds out-of-band and construct `Credentials`.
public final class BedrockProvider: APIProvider, @unchecked Sendable {
    public let api: String
    public let client: HTTPClient
    /// Fallback region used when neither the model ARN, the model `baseURL`
    /// host, nor `AWS_REGION`/`AWS_DEFAULT_REGION` pin a region.
    public let region: String
    public let credentialsProvider: @Sendable () async -> AWSSigV4.Credentials?
    public let service: String
    /// Snapshot of the environment used for region/auth resolution. Captured at
    /// init so tests can inject a deterministic environment.
    let environment: [String: String]
    /// Whether AWS shared config/credentials files may be consulted when
    /// `AWS_PROFILE` is present in `environment`. Disabled by default so SDK
    /// callers do not read `~/.aws/*` unless they opt in.
    let resolveProfileFiles: Bool

    public init(
        api: String = "bedrock-converse-stream",
        client: HTTPClient = URLSessionHTTPClient(),
        region: String = "us-east-1",
        service: String = "bedrock",
        environment: [String: String] = [:],
        resolveProfileFiles: Bool,
        credentialsProvider: (@Sendable () async -> AWSSigV4.Credentials?)? = nil
    ) {
        self.api = api
        self.client = client
        self.region = region
        self.service = service
        self.environment = environment
        self.resolveProfileFiles = resolveProfileFiles
        self.credentialsProvider = credentialsProvider ?? {
            // IAM static keys, then explicitly-enabled AWS_PROFILE
            // shared-credentials.
            if let creds = BedrockCredentials.fromEnv(environment) { return creds }
            if resolveProfileFiles, let profile = environment["AWS_PROFILE"], !profile.isEmpty {
                return BedrockCredentials.fromProfile(profile, env: environment)
            }
            return nil
        }
    }

    /// Bedrock API-key bearer token (`AWS_BEARER_TOKEN_BEDROCK`). When present we
    /// send `Authorization: Bearer …` and skip SigV4 entirely.
    var bearerToken: String? {
        guard let token = environment["AWS_BEARER_TOKEN_BEDROCK"], !token.isEmpty else { return nil }
        return token
    }

    public func stream(model: Model, context: Context, options: StreamOptions?) -> AssistantMessageStream {
        let out = AssistantMessageStream()
        Task.detached { await self.run(out: out, model: model, context: context, options: options) }
        return out
    }

    private func run(
        out: AssistantMessageStream,
        model: Model,
        context: Context,
        options: StreamOptions?
    ) async {
        // Region: ARN > configuredRegion (env) > endpoint host (gated) >
        // profile region > us-east-1. (pi precedence ladder.)
        let profileRegion: String? = {
            guard resolveProfileFiles,
                  let p = environment["AWS_PROFILE"], !p.isEmpty else { return nil }
            return BedrockRegion.regionFromProfile(p, env: environment)
        }()
        let effectiveRegion = BedrockRegion.resolve(
            modelId: model.id,
            baseURL: model.baseURL,
            env: environment,
            profileRegion: profileRegion
        )

        // Auth: bearer wins unless AWS_BEDROCK_SKIP_AUTH=1. With skip-auth set,
        // sign with real env creds if present, else dummy SigV4. Otherwise SigV4
        // needs real IAM creds. (pi `useBearerToken = bearer && !skipAuth`.)
        let skipAuth = environment["AWS_BEDROCK_SKIP_AUTH"] == "1"
        let rawBearer = bearerToken
        let useBearer = rawBearer != nil && !skipAuth

        let creds: AWSSigV4.Credentials?
        if useBearer {
            creds = nil
        } else if skipAuth {
            creds = (await credentialsProvider()) ?? BedrockCredentials.dummy
        } else {
            guard let resolved = await credentialsProvider() else {
                let msg = AssistantMessage.makeError(api: api, model: model, text: "AWS credentials unavailable")
                out.push(.error(reason: .error, error: msg))
                out.end(msg)
                return
            }
            creds = resolved
        }

        let host = "bedrock-runtime.\(effectiveRegion).amazonaws.com"
        let modelPath = model.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model.id
        let path = "/model/\(modelPath)/converse-stream"
        guard let url = URL(string: "https://\(host)\(path)") else {
            let msg = AssistantMessage.makeError(api: api, model: model, text: "Invalid Bedrock URL")
            out.push(.error(reason: .error, error: msg))
            out.end(msg)
            return
        }

        let body: Data
        do {
            body = try Self.encodeBody(model: model, context: context, options: options, env: environment)
        } catch {
            let msg = AssistantMessage.makeError(api: api, model: model, text: "Failed to encode request: \(error.displayDescription)")
            out.push(.error(reason: .error, error: msg))
            out.end(msg)
            return
        }

        var headers: [String: String] = [
            "content-type": "application/json",
            "accept": "application/vnd.amazon.eventstream",
        ]
        // Merge caller-supplied headers BEFORE signing so SigV4 covers them, and
        // drop reserved headers that would corrupt the signature or routing.
        // Previously these were applied after signing, leaving them unsigned and
        // able to clobber `authorization`/`host`. (pi signs custom headers and
        // strips `x-amz-*`/`authorization`/`host`.)
        for (k, v) in options?.headers ?? [:] {
            let lk = k.lowercased()
            if lk == "authorization" || lk == "host" || lk.hasPrefix("x-amz-") { continue }
            headers[k] = v
        }
        if useBearer, let bearer = rawBearer {
            // Bedrock API-key auth: skip SigV4, send a bearer token.
            headers["authorization"] = "Bearer \(bearer)"
            headers["host"] = host
        } else if let creds {
            headers = AWSSigV4.signPOST(
                url: url,
                body: body,
                region: effectiveRegion,
                service: service,
                credentials: creds,
                extraHeaders: headers
            )
        }

        do {
            let (response, stream) = try await client.stream(
                url: url,
                method: "POST",
                headers: headers,
                body: body,
                cancellation: options?.cancellation
            )
            if response.statusCode >= 400 {
                let failure = await ProviderFailure.http(response, body: stream)
                let msg = AssistantMessage.makeError(api: api, model: model, text: failure.message, failure: failure)
                out.push(.error(reason: .error, error: msg))
                out.end(msg)
                return
            }
            let state = BedrockStreamState(api: api, provider: model.provider, modelId: model.id)
            state.signal = options?.cancellation
            // Bridge external cancellation to the in-flight request (see
            // AnthropicProvider.run for the rationale).
            let driveTask = Task {
                try await self.drive(events: parseAWSEventStream(bytes: stream), out: out, state: state)
            }
            let cancelReg = options?.cancellation?.onCancel { _ in driveTask.cancel() }
            defer { cancelReg?.cancel() }
            try await driveTask.value
        } catch {
            if options?.cancellation?.isCancelled == true {
                let aborted = AssistantMessage.makeAborted(api: api, model: model)
                out.push(.error(reason: .aborted, error: aborted))
                out.end(aborted)
            } else {
                let failure = ProviderFailure.capture(error)
                let msg = AssistantMessage.makeError(api: api, model: model, text: failure.message, failure: failure)
                out.push(.error(reason: .error, error: msg))
                out.end(msg)
            }
        }
    }

    private func drive(
        events: AsyncThrowingStream<AWSEventMessage, Error>,
        out: AssistantMessageStream,
        state: BedrockStreamState
    ) async throws {
        var emittedStart = false
        var hasMessageStop = false
        for try await event in events {
            if state.signal?.isCancelled == true {
                let aborted = state.asAborted()
                out.push(.error(reason: .aborted, error: aborted))
                out.end(aborted)
                return
            }
            let type = event.headers[":event-type"] ?? ""
            let messageType = event.headers[":message-type"] ?? "event"

            if messageType == "exception" {
                let text: String = {
                    guard let obj = parseJSONObject(String(data: event.payload, encoding: .utf8) ?? ""),
                          case .object(let dict) = obj,
                          case .string(let msg) = dict["message"] ?? .null else {
                        return "Bedrock exception: \(type)"
                    }
                    return msg
                }()
                var err = state.asError(text: text)
                err.failure = ProviderFailure(message: text, providerCode: type)
                out.push(.error(reason: .error, error: err))
                out.end(err)
                return
            }

            guard let obj = parseJSONObject(String(data: event.payload, encoding: .utf8) ?? ""),
                  case .object(let payload) = obj else { continue }

            switch type {
            case "messageStart":
                if !emittedStart {
                    out.push(.start(partial: state.snapshot()))
                    emittedStart = true
                }
            case "contentBlockStart":
                let blockIndex: Int = {
                    if case .int(let v) = payload["contentBlockIndex"] ?? .null { return v } else { return 0 }
                }()
                if case .object(let start) = payload["start"] ?? .null {
                    if case .object(let toolUse) = start["toolUse"] ?? .null {
                        let id: String = {
                            if case .string(let v) = toolUse["toolUseId"] ?? .null { return v } else { return "" }
                        }()
                        let name: String = {
                            if case .string(let v) = toolUse["name"] ?? .null { return v } else { return "" }
                        }()
                        let index = state.noteToolUseBlock(at: blockIndex, id: id, name: name)
                        if !emittedStart {
                            out.push(.start(partial: state.snapshot()))
                            emittedStart = true
                        }
                        out.push(.toolCallStart(contentIndex: index, partial: state.snapshot()))
                    }
                }
            case "contentBlockDelta":
                let blockIndex: Int = {
                    if case .int(let v) = payload["contentBlockIndex"] ?? .null { return v } else { return 0 }
                }()
                guard case .object(let delta) = payload["delta"] ?? .null else { break }
                if case .string(let text) = delta["text"] ?? .null {
                    let (index, firstSeen) = state.noteTextBlock(at: blockIndex)
                    if !emittedStart {
                        out.push(.start(partial: state.snapshot()))
                        emittedStart = true
                    }
                    if firstSeen {
                        out.push(.textStart(contentIndex: index, partial: state.snapshot()))
                    }
                    state.appendText(index: index, text: text)
                    out.push(.textDelta(contentIndex: index, delta: text, partial: state.snapshot()))
                }
                if case .object(let reasoning) = delta["reasoningContent"] ?? .null {
                    let (index, firstSeen) = state.noteThinkingBlock(at: blockIndex)
                    if !emittedStart {
                        out.push(.start(partial: state.snapshot()))
                        emittedStart = true
                    }
                    if firstSeen {
                        out.push(.thinkingStart(contentIndex: index, partial: state.snapshot()))
                    }
                    if case .string(let text) = reasoning["text"] ?? .null {
                        state.appendThinking(index: index, text: text)
                        out.push(.thinkingDelta(contentIndex: index, delta: text, partial: state.snapshot()))
                    }
                    // Capture the reasoning signature delta so a replayed thinking
                    // block carries a valid signature — Claude-on-Bedrock rejects a
                    // signed thinking block replayed without one, and `encodeMessages`
                    // otherwise drops it. Mirrors pi and the AnthropicProvider's
                    // `signature_delta` handling.
                    if case .string(let sig) = reasoning["signature"] ?? .null {
                        state.appendSignature(index: index, signature: sig)
                    }
                    if case .string(let redacted) = reasoning["redactedContent"] ?? .null, !redacted.isEmpty {
                        if state.appendRedactedContent(index: index, base64Chunk: redacted) {
                            out.push(.thinkingDelta(contentIndex: index, delta: "[Reasoning redacted]", partial: state.snapshot()))
                        }
                    }
                }
                if case .object(let toolUse) = delta["toolUse"] ?? .null,
                   case .string(let input) = toolUse["input"] ?? .null {
                    if let index = state.toolCallIndex(at: blockIndex) {
                        state.appendToolCallArgs(index: index, chunk: input)
                        out.push(.toolCallDelta(contentIndex: index, delta: input, partial: state.snapshot()))
                    }
                }
            case "contentBlockStop":
                let blockIndex: Int = {
                    if case .int(let v) = payload["contentBlockIndex"] ?? .null { return v } else { return 0 }
                }()
                state.finishBlock(at: blockIndex) { event in out.push(event) }
            case "messageStop":
                hasMessageStop = true
                if case .string(let reason) = payload["stopReason"] ?? .null {
                    let mapped = Self.mapStopReason(reason)
                    state.stopReason = mapped.stopReason
                    if let errorMessage = mapped.errorMessage {
                        state.errorMessage = errorMessage
                    }
                }
            case "metadata":
                if case .object(let usage) = payload["usage"] ?? .null {
                    state.applyUsage(usage)
                }
            default:
                break
            }
        }

        if state.signal?.isCancelled == true {
            let aborted = state.asAborted()
            out.push(.error(reason: .aborted, error: aborted))
            out.end(aborted)
            return
        }
        state.finalizePending { event in out.push(event) }
        var final = state.finalize()
        if !hasMessageStop {
            final.stopReason = .error
            final.errorMessage = "Bedrock stream ended without messageStop"
        }
        if final.stopReason == .error { out.push(.error(reason: .error, error: final)) }
        else { out.push(.done(reason: final.stopReason, message: final)) }
        out.end(final)
    }

    // MARK: - Encoding

    private static let emptyTextPlaceholder = "<empty>"

    private static func encodeBody(
        model: Model,
        context: Context,
        options: StreamOptions?,
        env: [String: String] = [:]
    ) throws -> Data {
        let retention = options?.cacheRetention ?? CacheRetention.short
        let cachePoint: [String: Any]? = retention != .none && supportsPromptCaching(model: model, env: env)
            ? makeCachePoint(retention: retention, model: model)
            : nil
        var context = context
        context.messages = normalizeToolCallIds(TransformMessages.normalize(context.messages, model: model))

        var root: [String: Any] = [
            "messages": encodeMessages(model: model, context: context, cachePoint: cachePoint),
        ]
        if let sys = context.systemPrompt, !sys.isEmpty {
            var system: [[String: Any]] = [["text": sys]]
            if let cachePoint { system.append(cachePoint) }
            root["system"] = system
        }
        var inference: [String: Any] = [:]
        if let t = options?.temperature, !AnthropicProvider.refusesTemperature(model.id) {
            inference["temperature"] = t
        }
        let maxTokens = OutputTokenPolicy.effectiveLimit(
            for: model,
            requested: options?.maxTokens
        )
        if let m = maxTokens { inference["maxTokens"] = m }
        if !inference.isEmpty { root["inferenceConfig"] = inference }
        if let tools = context.tools, !tools.isEmpty {
            let claude = isAnthropicClaudeModel(model)
            var toolEntries: [[String: Any]] = tools.map { tool -> [String: Any] in
                // Claude refuses a tool whose schema is a union at its
                // root wherever it is served ("input_schema does not
                // support oneOf, allOf, or anyOf at the top level"), and
                // one such tool fails every request that offers it.
                let parameters = claude ? ToolSchemaRoot.objectRoot(tool.parameters) : tool.parameters
                let schema: Any = anyFromJSONValue(parameters) ?? [String: Any]()
                return [
                    "toolSpec": [
                        "name": tool.name,
                        "description": tool.description,
                        "inputSchema": ["json": schema],
                    ] as [String: Any],
                ]
            }
            // Bedrock Converse supports `cachePoint` inside `toolConfig.tools`
            // for Anthropic Claude models; Amazon Nova rejects tool cache points.
            if let cachePoint, claude, model.compat?.supportsCacheControlOnTools != false {
                toolEntries.append(cachePoint)
            }
            var toolConfig: [String: Any] = ["tools": toolEntries]
            if let choice = encodeToolChoice(options?.toolChoice, model: model) {
                toolConfig["toolChoice"] = choice
            }
            root["toolConfig"] = toolConfig
        }
        // Only Anthropic Claude models accept the `thinking` field via Bedrock
        // Converse; injecting it for Nova/Llama/Titan/etc. is a 400. (pi gates
        // this on `isAnthropicClaudeModel`.)
        if let extras = buildAdditionalModelRequestFields(model: model, options: options, env: env) {
            root["additionalModelRequestFields"] = extras
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// Lowercased id+name plus a normalized variant where runs of whitespace /
    /// `.` / `_` / `:` collapse to a single `-` (so `claude-opus-4.8` matches
    /// `opus-4-8`). Mirrors pi `getModelMatchCandidates`.
    private static func modelMatchCandidates(_ model: Model) -> [String] {
        [model.id, model.name].flatMap { value -> [String] in
            let lower = value.lowercased()
            let normalized = lower.replacingOccurrences(
                of: "[\\s_.:]+",
                with: "-",
                options: .regularExpression
            )
            return [lower, normalized]
        }
    }

    /// Claude from 4.6 on thinks only adaptively: a budget is answered 400
    /// "claude-opus-5-5 requires adaptive thinking" (magpie 72fd0cb4, measured
    /// on the Messages API; its adaptiveOnly test carries Bedrock's spelling
    /// of the id). `opus-5` covers Opus 5 and 5.5, `sonnet-5` Sonnet 5 and 5.5.
    private static func supportsAdaptiveThinking(_ model: Model) -> Bool {
        let c = modelMatchCandidates(model)
        return c.contains { $0.contains("opus-4-6") || $0.contains("opus-4-7")
            || $0.contains("opus-4-8") || $0.contains("opus-5") || $0.contains("sonnet-4-6")
            || $0.contains("sonnet-5") || $0.contains("fable-5") }
    }

    private static func supportsNativeXhighEffort(_ model: Model) -> Bool {
        let c = modelMatchCandidates(model)
        return c.contains { $0.contains("opus-4-7") || $0.contains("opus-4-8") || $0.contains("fable-5") }
    }

    private static func mapThinkingLevelToEffort(_ model: Model, _ level: ReasoningLevel) -> String {
        if level == .xhigh, supportsNativeXhighEffort(model) { return "xhigh" }
        let clamped = clampThinkingLevel(model, ModelThinkingLevel(reasoning: level))
        if let mapped = model.thinkingLevelMap?[clamped.rawValue], let m = mapped { return m }
        switch clamped {
        case .minimal, .low: return "low"
        case .medium: return "medium"
        case .off, .high, .xhigh, .max: return "high"
        }
    }

    /// Whether the resolved Bedrock target is GovCloud (us-gov-*). pi uses the
    /// configured region (option/AWS_REGION/AWS_DEFAULT_REGION); kwwk has no
    /// option.region so it uses env region plus the model-id partition prefix.
    private static func isGovCloudBedrockTarget(model: Model, env: [String: String]) -> Bool {
        if let r = BedrockRegion.fromEnv(env)?.lowercased(), r.hasPrefix("us-gov-") { return true }
        let id = model.id.lowercased()
        return id.hasPrefix("us-gov.") || id.hasPrefix("arn:aws-us-gov:")
    }

    /// Builds `additionalModelRequestFields` for reasoning. Returns nil unless
    /// the caller requested reasoning, the model declares `reasoning`, and it is
    /// an Anthropic Claude model. Mirrors pi `buildAdditionalModelRequestFields`.
    static func buildAdditionalModelRequestFields(
        model: Model,
        options: StreamOptions?,
        env: [String: String]
    ) -> [String: Any]? {
        guard let reasoning = options?.reasoning, model.reasoning else { return nil }
        guard isAnthropicClaudeModel(model) else { return nil }

        let display: String? = isGovCloudBedrockTarget(model: model, env: env)
            ? nil
            : (options?.thinkingDisplay?.rawValue ?? "summarized")

        var result: [String: Any]
        if supportsAdaptiveThinking(model) {
            var thinking: [String: Any] = ["type": "adaptive"]
            if let display { thinking["display"] = display }
            result = [
                "thinking": thinking,
                "output_config": ["effort": mapThinkingLevelToEffort(model, reasoning)],
            ]
        } else {
            let defaults: [ReasoningLevel: Int] = [
                .minimal: 1024, .low: 2048, .medium: 8192, .high: 16384,
                .xhigh: 16384, .max: 16384,
            ]
            let budgetLevel: ReasoningLevel = reasoning == .xhigh || reasoning == .max ? .high : reasoning
            let budget = options?.thinkingBudgets?.budget(for: budgetLevel) ?? defaults[reasoning]!
            var thinking: [String: Any] = ["type": "enabled", "budget_tokens": budget]
            if let display { thinking["display"] = display }
            result = ["thinking": thinking]
            if options?.interleavedThinking ?? true {
                result["anthropic_beta"] = ["interleaved-thinking-2025-05-14"]
            }
        }
        return result
    }

    /// Whether a Bedrock model is an Anthropic Claude model (plain id, regional
    /// `us.`/`eu.`/`apac.` prefix, or inference-profile ARN all carry the name).
    private static func isAnthropicClaudeModel(_ model: Model) -> Bool {
        let id = model.id.lowercased()
        return id.contains("claude") || id.contains("anthropic")
    }

    /// Builds the `cachePoint` content block. `{"cachePoint":{"type":"default"}}`,
    /// plus a 1h ttl for long retention on Bedrock's cache-capable Claude models.
    private static func makeCachePoint(retention: CacheRetention, model: Model) -> [String: Any] {
        var point: [String: Any] = ["type": "default"]
        if retention == .long && isAnthropicClaudeModel(model) {
            point["ttl"] = "1h"
        }
        return ["cachePoint": point]
    }

    private static func encodeMessages(
        model: Model,
        context: Context,
        cachePoint: [String: Any]? = nil
    ) -> [[String: Any]] {
        var out: [[String: Any]] = []
        var index = 0
        while index < context.messages.count {
            let message = context.messages[index]
            switch message {
            case .system:
                // Bedrock Converse has no mid-conversation tool changes; the
                // top-level tool list already holds every current tool.
                break
            case .user(let u):
                var parts: [[String: Any]] = []
                for block in u.content {
                    switch block {
                    case .text(let t):
                        if let text = nonBlankText(t.text) { parts.append(text) }
                    case .image(let i):
                        parts.append([
                            "image": [
                                "format": Self.imageFormat(i.mimeType),
                                "source": ["bytes": i.data],
                            ],
                        ])
                    case .audio(let a):
                        parts.append([
                            "audio": [
                                "format": AudioNormalizer.inputAudioFormat(forMimeType: a.mimeType),
                                "source": ["bytes": a.data],
                            ],
                        ])
                    }
                }
                if parts.isEmpty { parts.append(["text": emptyTextPlaceholder]) }
                out.append(["role": "user", "content": parts])

            case .assistant(let a):
                var parts: [[String: Any]] = []
                for block in a.content {
                    switch block {
                    // `TransformMessages.normalize` already made images text.
                    case .fallback, .image: break
                    case .text(let t):
                        if let text = nonBlankText(t.text) { parts.append(text) }
                    case .thinking(let th):
                        if model.compat?.supportsReasoningReplay == false { break }
                        if th.redacted == true {
                            if let data = th.thinkingSignature, !data.isEmpty {
                                parts.append(["reasoningContent": ["redactedContent": data]])
                            }
                            break
                        }
                        if supportsThinkingSignature(model: model) {
                            if let signature = th.thinkingSignature,
                               !signature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                // Keep signature-only thinking blocks even when visible
                                // text is empty (e.g. `thinkingDisplay: "omitted"`).
                                parts.append([
                                    "reasoningContent": [
                                        "reasoningText": [
                                            "text": th.thinking,
                                            "signature": signature,
                                        ],
                                    ],
                                ])
                            } else {
                                // Unsigned thinking cannot be sent to Claude-on-Bedrock
                                // and must not be degraded to plain assistant text
                                // (replaying reasoning as text triggers `reasoning_extraction`
                                // refusals). Drop it instead.
                                break
                            }
                        } else if !th.thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            parts.append([
                                "reasoningContent": [
                                    "reasoningText": ["text": th.thinking],
                                ],
                            ])
                        }
                    case .toolCall(let tc):
                        let input: Any = anyFromJSONValue(tc.arguments) ?? [String: Any]()
                        parts.append([
                            "toolUse": [
                                "toolUseId": tc.id,
                                "name": tc.name,
                                "input": input,
                            ] as [String: Any],
                        ])
                    }
                }
                if !parts.isEmpty {
                    out.append(["role": "assistant", "content": parts])
                }

            case .toolResult:
                var content: [[String: Any]] = []
                var j = index
                while j < context.messages.count {
                    guard case .toolResult(let tr) = context.messages[j] else { break }
                    content.append(makeToolResultEntry(tr))
                    j += 1
                }
                out.append(["role": "user", "content": content])
                index = j
                continue
            }
            index += 1
        }
        // Append a cache point to the last user message so Bedrock caches the
        // full prefix up to and including the latest turn.
        if let cachePoint,
           let lastIndex = out.indices.reversed().first(where: { out[$0]["role"] as? String == "user" }),
           var content = out[lastIndex]["content"] as? [[String: Any]] {
            content.append(cachePoint)
            out[lastIndex]["content"] = content
        }
        return out
    }

    private static func makeToolResultEntry(_ tr: ToolResultMessage) -> [String: Any] {
        var content: [[String: Any]] = []
        for block in tr.content {
            switch block {
            case .text(let t):
                if let text = nonBlankText(t.text) { content.append(text) }
            case .image(let i):
                content.append([
                    "image": [
                        "format": imageFormat(i.mimeType),
                        "source": ["bytes": i.data],
                    ],
                ])
            case .audio(let a):
                content.append(["text": "(audio omitted: \(a.mimeType))"])
            }
        }
        if content.isEmpty { content.append(["text": emptyTextPlaceholder]) }
        let toolResult: [String: Any] = [
            "toolUseId": tr.toolCallId,
            "content": content,
            "status": tr.isError ? "error" : "success",
        ]
        return ["toolResult": toolResult]
    }

    private static func nonBlankText(_ text: String) -> [String: Any]? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : ["text": text]
    }

    private static func normalizeToolCallIds(_ messages: [Message]) -> [Message] {
        var map: [String: String] = [:]
        func normalize(_ id: String) -> String {
            if let existing = map[id] { return existing }
            let sanitized = id.map { ch -> Character in
                if ch.isLetter || ch.isNumber || ch == "_" || ch == "-" { return ch }
                return "_"
            }
            let value = String(sanitized.prefix(64))
            let resolved = value.isEmpty ? "tool_use" : value
            map[id] = resolved
            return resolved
        }

        return messages.map { message in
            switch message {
            case .assistant(var a):
                a.content = a.content.map { block in
                    guard case .toolCall(var tc) = block else { return block }
                    tc.id = normalize(tc.id)
                    return .toolCall(tc)
                }
                return .assistant(a)
            case .toolResult(var tr):
                tr.toolCallId = normalize(tr.toolCallId)
                return .toolResult(tr)
            case .user, .system:
                return message
            }
        }
    }

    private static func supportsPromptCaching(model: Model, env: [String: String]) -> Bool {
        if env["AWS_BEDROCK_FORCE_CACHE"] == "1" { return true }
        let candidates = modelMatchCandidates(model)
        if candidates.contains(where: { $0.contains("amazon.nova-") }) {
            return true
        }
        guard candidates.contains(where: { $0.contains("claude") }) else {
            return false
        }
        return candidates.contains(where: {
            $0.contains("-4-")
                || $0.contains("4-8")
                || $0.contains("-5-")
                || $0.contains("opus-5")
                || $0.contains("sonnet-5")
                || $0.contains("haiku-5")
                || $0.contains("fable-5")
                || $0.contains("claude-3-7-sonnet")
                || $0.contains("claude-3-5-haiku")
        })
    }

    private static func supportsThinkingSignature(model: Model) -> Bool {
        [model.id, model.name].map { $0.lowercased() }.contains { value in
            value.contains("anthropic.claude")
                || value.contains("anthropic/claude")
                || value.contains("claude")
        }
    }

    private static func encodeToolChoice(_ choice: ToolChoice?, model: Model) -> Any? {
        guard let choice else { return nil }
        let forced = !AnthropicProvider.refusesForcedToolChoice(model.id)
        switch choice {
        case .auto: return ["auto": [:] as [String: Any]]
        case .none: return nil // Converse doesn't expose a `none` — drop.
        case .required: return [forced ? "any" : "auto": [:] as [String: Any]]
        case .tool(let name): return forced ? ["tool": ["name": name]] : ["auto": [:] as [String: Any]]
        }
    }

    private static func imageFormat(_ mimeType: String) -> String {
        switch mimeType {
        case "image/png": return "png"
        case "image/jpeg": return "jpeg"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        default: return "png"
        }
    }

    /// Unhandled stop reasons (e.g. `guardrail_intervened`, `content_filtered`)
    /// map to `.error` and carry the raw reason as the error message so the
    /// failure is diagnosable instead of "an unknown error occurred".
    private static func mapStopReason(_ raw: String) -> (stopReason: StopReason, errorMessage: String?) {
        switch raw {
        case "end_turn", "stop_sequence": return (.stop, nil)
        case "max_tokens": return (.length, nil)
        case "model_context_window_exceeded": return (.error, raw)
        case "tool_use": return (.toolUse, nil)
        default: return (.error, raw.isEmpty ? nil : raw)
        }
    }
}
