import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import KWWKAI

@Suite("Bedrock region derivation")
struct BedrockRegionTests {

    @Test("extracts region from an inference-profile ARN")
    func arnRegion() {
        #expect(BedrockRegion.fromARN(
            "arn:aws:bedrock:eu-west-1:123456789012:inference-profile/anthropic.claude-sonnet-4"
        ) == "eu-west-1")
        #expect(BedrockRegion.fromARN(
            "arn:aws:bedrock:ap-southeast-2:1:foundation-model/x"
        ) == "ap-southeast-2")
        // Partition-qualified (GovCloud).
        #expect(BedrockRegion.fromARN(
            "arn:aws-us-gov:bedrock:us-gov-west-1:1:inference-profile/x"
        ) == "us-gov-west-1")
    }

    @Test("returns nil for non-ARN / non-bedrock ids")
    func arnRegionNil() {
        #expect(BedrockRegion.fromARN("anthropic.claude-sonnet-4-20250514-v1:0") == nil)
        #expect(BedrockRegion.fromARN("arn:aws:s3:::bucket") == nil)
        #expect(BedrockRegion.fromARN("arn:aws:bedrock::1:x") == nil)
    }

    @Test("extracts region from a standard bedrock-runtime endpoint host")
    func endpointRegion() {
        #expect(BedrockRegion.fromEndpointHost(
            "https://bedrock-runtime.eu-central-1.amazonaws.com"
        ) == "eu-central-1")
        #expect(BedrockRegion.fromEndpointHost(
            "https://bedrock-runtime-fips.us-east-2.amazonaws.com/model/x"
        ) == "us-east-2")
        #expect(BedrockRegion.fromEndpointHost(
            "https://bedrock-runtime.cn-north-1.amazonaws.com.cn"
        ) == "cn-north-1")
        // Bare host without scheme.
        #expect(BedrockRegion.fromEndpointHost(
            "bedrock-runtime.ap-northeast-1.amazonaws.com"
        ) == "ap-northeast-1")
    }

    @Test("returns nil for custom / VPC / proxy endpoints")
    func endpointRegionNil() {
        #expect(BedrockRegion.fromEndpointHost("https://my-proxy.internal:8443") == nil)
        #expect(BedrockRegion.fromEndpointHost("https://bedrock.example.com") == nil)
        #expect(BedrockRegion.fromEndpointHost(nil) == nil)
        #expect(BedrockRegion.fromEndpointHost("") == nil)
    }

    @Test("resolution order: ARN > configuredRegion (env) > endpoint host > us-east-1")
    func resolutionOrder() {
        // ARN wins over everything.
        #expect(BedrockRegion.resolve(
            modelId: "arn:aws:bedrock:eu-west-3:1:inference-profile/x",
            baseURL: "https://bedrock-runtime.us-east-1.amazonaws.com",
            env: ["AWS_REGION": "us-west-2"]
        ) == "eu-west-3")

        // configuredRegion (env) wins over a standard endpoint host (pi order).
        #expect(BedrockRegion.resolve(
            modelId: "anthropic.claude",
            baseURL: "https://bedrock-runtime.ap-south-1.amazonaws.com",
            env: ["AWS_REGION": "us-west-2"]
        ) == "us-west-2")

        // Env wins when no ARN / standard host.
        #expect(BedrockRegion.resolve(
            modelId: "anthropic.claude",
            baseURL: "https://proxy.internal",
            env: ["AWS_DEFAULT_REGION": "sa-east-1"]
        ) == "sa-east-1")

        // us-east-1 when nothing pins a region.
        #expect(BedrockRegion.resolve(
            modelId: "anthropic.claude",
            baseURL: nil,
            env: [:]
        ) == "us-east-1")
    }

    @Test("configuredRegion (AWS_REGION) outranks a standard endpoint host")
    func envOutranksEndpoint() {
        #expect(BedrockRegion.resolve(
            modelId: "anthropic.claude",
            baseURL: "https://bedrock-runtime.ap-south-1.amazonaws.com",
            env: ["AWS_REGION": "us-west-2"]
        ) == "us-west-2")
    }

    @Test("endpoint host used only when no configured region and no ambient profile")
    func endpointOnlyWithoutConfigOrProfile() {
        #expect(BedrockRegion.resolve(
            modelId: "anthropic.claude",
            baseURL: "https://bedrock-runtime.ap-south-1.amazonaws.com",
            env: [:]
        ) == "ap-south-1")
        // Ambient profile present -> endpoint host NOT used as override.
        #expect(BedrockRegion.resolve(
            modelId: "anthropic.claude",
            baseURL: "https://bedrock-runtime.ap-south-1.amazonaws.com",
            env: ["AWS_PROFILE": "work"],
            profileRegion: "eu-central-1"
        ) == "eu-central-1")
    }
}

@Suite("Bedrock credentials resolution")
struct BedrockCredentialsTests {

    @Test("reads static IAM keys from env, including session token")
    func envKeys() {
        let creds = BedrockCredentials.fromEnv([
            "AWS_ACCESS_KEY_ID": "AKID",
            "AWS_SECRET_ACCESS_KEY": "SECRET",
            "AWS_SESSION_TOKEN": "TOKEN",
        ])
        #expect(creds?.accessKeyId == "AKID")
        #expect(creds?.secretAccessKey == "SECRET")
        #expect(creds?.sessionToken == "TOKEN")
    }

    @Test("returns nil when keys are missing or empty")
    func envKeysMissing() {
        #expect(BedrockCredentials.fromEnv([:]) == nil)
        #expect(BedrockCredentials.fromEnv(["AWS_ACCESS_KEY_ID": ""]) == nil)
        #expect(BedrockCredentials.fromEnv(["AWS_ACCESS_KEY_ID": "k"]) == nil)
    }

    @Test("parses the named profile from a shared credentials file")
    func profileParsing() {
        let ini = """
        [default]
        aws_access_key_id = DEFAULTKEY
        aws_secret_access_key = DEFAULTSECRET

        [work]
        aws_access_key_id = WORKKEY
        aws_secret_access_key = WORKSECRET
        aws_session_token = WORKTOKEN
        """
        let def = BedrockCredentials.iniSection(named: "default", in: ini)
        #expect(def?["aws_access_key_id"] == "DEFAULTKEY")
        let work = BedrockCredentials.iniSection(named: "work", in: ini)
        #expect(work?["aws_secret_access_key"] == "WORKSECRET")
        #expect(work?["aws_session_token"] == "WORKTOKEN")
        #expect(BedrockCredentials.iniSection(named: "missing", in: ini) == nil)
    }

    @Test("handles `[profile name]` headers used in ~/.aws/config")
    func profileHeaderForm() {
        let ini = """
        [profile staging]
        aws_access_key_id = STAGEKEY
        aws_secret_access_key = STAGESECRET
        """
        let section = BedrockCredentials.iniSection(named: "staging", in: ini)
        #expect(section?["aws_access_key_id"] == "STAGEKEY")
    }

    @Test("loads credentials from an env-pointed shared credentials file")
    func profileFromFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bedrock-creds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("credentials")
        try """
        [default]
        aws_access_key_id = FILEKEY
        aws_secret_access_key = FILESECRET
        """.write(to: file, atomically: true, encoding: .utf8)

        let creds = BedrockCredentials.fromProfile(
            "default",
            env: ["AWS_SHARED_CREDENTIALS_FILE": file.path]
        )
        #expect(creds?.accessKeyId == "FILEKEY")
        #expect(creds?.secretAccessKey == "FILESECRET")
        #expect(creds?.sessionToken == nil)
    }

    @Test("reads region from a named profile in AWS_CONFIG_FILE")
    func profileRegionFromConfig() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bedrock-cfg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("config")
        try "[profile work]\nregion = eu-central-1\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(BedrockRegion.regionFromProfile(
            "work", env: ["AWS_CONFIG_FILE": file.path]) == "eu-central-1")
        #expect(BedrockRegion.regionFromProfile(
            "missing", env: ["AWS_CONFIG_FILE": file.path]) == nil)
    }
}

@Suite("Bedrock cache points + bearer auth")
struct BedrockCacheAndAuthTests {

    static let model = Model(
        id: "anthropic.claude-sonnet-4-20250514-v1:0",
        name: "claude",
        api: "bedrock-converse-stream",
        provider: "amazon-bedrock",
        contextWindow: 200_000,
        maxTokens: 8192
    )

    private static func longCacheModel() -> Model {
        var m = model
        var compat = ModelCompat()
        compat.supportsLongCacheRetention = true
        m.compat = compat
        return m
    }

    private static func frames(_ pairs: [(String, String)]) -> Data {
        var out = Data()
        for (type, payload) in pairs {
            out.append(encodeAWSEventFrame(
                headers: [":event-type": type, ":message-type": "event"],
                payload: Data(payload.utf8)
            ))
        }
        return out
    }

    private static func endFrames() -> Data {
        frames([
            ("messageStart", "{\"role\":\"assistant\"}"),
            ("messageStop", "{\"stopReason\":\"end_turn\"}"),
        ])
    }

    private final class ByteStubClient: HTTPClient, @unchecked Sendable {
        let body: Data
        var lastRequest: (url: URL, method: String, headers: [String: String], body: Data?)?
        init(body: Data) { self.body = body }
        func stream(
            url: URL, method: String, headers: [String: String], body requestBody: Data?,
            cancellation: CancellationHandle?
        ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
            lastRequest = (url, method, headers, requestBody)
            let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["content-type": "application/vnd.amazon.eventstream"]
            )!
            let bodyData = body
            let stream = AsyncThrowingStream<Data, Error> { cont in
                Task { cont.yield(bodyData); cont.finish() }
            }
            return (response, stream)
        }
    }

    private static func send(
        model: Model,
        options: StreamOptions?,
        env: [String: String] = [:],
        context: Context? = nil
    ) async -> ByteStubClient {
        let client = ByteStubClient(body: endFrames())
        let provider = BedrockProvider(
            client: client,
            region: "us-east-1",
            environment: env,
            resolveProfileFiles: false,
            credentialsProvider: { AWSSigV4.Credentials(accessKeyId: "k", secretAccessKey: "s") }
        )
        _ = provider.stream(
            model: model,
            context: context ?? Context(systemPrompt: "Be concise.", messages: [.user(UserMessage(text: "hi"))]),
            options: options
        )
        for _ in 0..<200 where client.lastRequest == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return client
    }

    private static func decode(_ client: ByteStubClient) throws -> [String: Any] {
        let data = client.lastRequest?.body ?? Data()
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    @Test("AWS profile files are explicit opt-in")
    func profileFilesAreExplicitOptIn() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bedrock-profile-opt-in-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let credentials = dir.appendingPathComponent("credentials")
        try """
        [work]
        aws_access_key_id = PROFILEKEY
        aws_secret_access_key = PROFILESECRET
        """.write(to: credentials, atomically: true, encoding: .utf8)

        let config = dir.appendingPathComponent("config")
        try "[profile work]\nregion = eu-west-1\n".write(to: config, atomically: true, encoding: .utf8)

        let env = [
            "AWS_PROFILE": "work",
            "AWS_SHARED_CREDENTIALS_FILE": credentials.path,
            "AWS_CONFIG_FILE": config.path,
        ]

        let blockedClient = ByteStubClient(body: Self.endFrames())
        let blockedProvider = BedrockProvider(
            client: blockedClient,
            environment: env,
            resolveProfileFiles: false
        )
        var terminal: AssistantMessage?
        for await event in blockedProvider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        ) {
            if case .error(_, let err) = event { terminal = err }
        }
        #expect(blockedClient.lastRequest == nil)
        #expect(terminal?.errorMessage == "AWS credentials unavailable")

        let allowedClient = ByteStubClient(body: Self.endFrames())
        let allowedProvider = BedrockProvider(
            client: allowedClient,
            environment: env,
            resolveProfileFiles: true
        )
        _ = allowedProvider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        for _ in 0..<200 where allowedClient.lastRequest == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(allowedClient.lastRequest?.url.host == "bedrock-runtime.eu-west-1.amazonaws.com")
        #expect(allowedClient.lastRequest?.headers["authorization"]?.contains("Credential=PROFILEKEY/") == true)
    }

    @Test("no cache points when cacheRetention is none; nil defaults to short")
    func noCachePoints() async throws {
        let noneClient = await Self.send(
            model: Self.model,
            options: StreamOptions(cacheRetention: CacheRetention.none)
        )
        let noneJSON = try Self.decode(noneClient)
        let noneSystem = noneJSON["system"] as? [[String: Any]] ?? []
        #expect(noneSystem.allSatisfy { $0["cachePoint"] == nil })
        let noneMessages = noneJSON["messages"] as? [[String: Any]] ?? []
        let noneContent = noneMessages.last?["content"] as? [[String: Any]] ?? []
        #expect(noneContent.allSatisfy { $0["cachePoint"] == nil })

        // Omitting cacheRetention defaults to .short, matching Anthropic and OpenAI.
        let defaultClient = await Self.send(model: Self.model, options: nil)
        let defaultJSON = try Self.decode(defaultClient)
        let defaultSystem = (defaultJSON["system"] as? [[String: Any]] ?? [])
            .compactMap { $0["cachePoint"] as? [String: Any] }
        #expect(defaultSystem.count == 1)
        #expect(defaultSystem.first?["type"] as? String == "default")
        #expect(defaultSystem.first?["ttl"] == nil)
        let defaultMsg = ((defaultJSON["messages"] as? [[String: Any]] ?? []).last?["content"] as? [[String: Any]] ?? [])
            .compactMap { $0["cachePoint"] as? [String: Any] }
        #expect(defaultMsg.count == 1)
        #expect(defaultMsg.first?["type"] as? String == "default")
        #expect(defaultMsg.first?["ttl"] == nil)
    }

    @Test("emits default cache points on system + last message for short retention")
    func shortCachePoints() async throws {
        let client = await Self.send(
            model: Self.model,
            options: StreamOptions(cacheRetention: .short)
        )
        let json = try Self.decode(client)

        let system = json["system"] as? [[String: Any]] ?? []
        let sysCache = system.compactMap { $0["cachePoint"] as? [String: Any] }
        #expect(sysCache.count == 1)
        #expect(sysCache.first?["type"] as? String == "default")
        #expect(sysCache.first?["ttl"] == nil)

        let messages = json["messages"] as? [[String: Any]] ?? []
        let lastContent = messages.last?["content"] as? [[String: Any]] ?? []
        let msgCache = lastContent.compactMap { $0["cachePoint"] as? [String: Any] }
        #expect(msgCache.count == 1)
        #expect(msgCache.first?["type"] as? String == "default")
        #expect(msgCache.first?["ttl"] == nil)
    }

    @Test("long retention adds 1h ttl on cache-capable Claude models")
    func longCacheTTL() async throws {
        let plain = await Self.send(
            model: Self.model,
            options: StreamOptions(cacheRetention: .long)
        )
        let plainJSON = try Self.decode(plain)
        let plainSys = (plainJSON["system"] as? [[String: Any]] ?? [])
            .compactMap { $0["cachePoint"] as? [String: Any] }
        #expect(plainSys.first?["type"] as? String == "default")
        #expect(plainSys.first?["ttl"] as? String == "1h")

        let long = await Self.send(
            model: Self.longCacheModel(),
            options: StreamOptions(cacheRetention: .long)
        )
        let longJSON = try Self.decode(long)
        let longSys = (longJSON["system"] as? [[String: Any]] ?? [])
            .compactMap { $0["cachePoint"] as? [String: Any] }
        #expect(longSys.first?["ttl"] as? String == "1h")
        let longMsg = ((longJSON["messages"] as? [[String: Any]] ?? []).last?["content"] as? [[String: Any]] ?? [])
            .compactMap { $0["cachePoint"] as? [String: Any] }
        #expect(longMsg.first?["ttl"] as? String == "1h")
    }

    @Test("cache points are gated to supported Claude models unless forced")
    func promptCacheModelGate() async throws {
        var nonClaude = Self.model
        nonClaude.id = "cohere.command-r-plus-v1:0"
        nonClaude.name = "Command R+"

        let gated = await Self.send(
            model: nonClaude,
            options: StreamOptions(cacheRetention: .short)
        )
        let gatedJSON = try Self.decode(gated)
        let gatedSystem = gatedJSON["system"] as? [[String: Any]] ?? []
        #expect(gatedSystem.allSatisfy { $0["cachePoint"] == nil })
        let gatedMessageContent = (
            (gatedJSON["messages"] as? [[String: Any]] ?? []).last?["content"] as? [[String: Any]]
        ) ?? []
        #expect(gatedMessageContent.allSatisfy { $0["cachePoint"] == nil })

        let forced = await Self.send(
            model: nonClaude,
            options: StreamOptions(cacheRetention: .short),
            env: ["AWS_BEDROCK_FORCE_CACHE": "1"]
        )
        let forcedJSON = try Self.decode(forced)
        let forcedSystem = (forcedJSON["system"] as? [[String: Any]] ?? [])
            .compactMap { $0["cachePoint"] as? [String: Any] }
        #expect(forcedSystem.first?["type"] as? String == "default")
    }

    @Test("Claude 5 / 4.8 and Amazon Nova emit cache points, with tool cachePoint and 1h TTL scoped to Claude")
    func claude5AndNovaPromptCaching() async throws {
        let tool = Tool(name: "read", description: "read file", parameters: ["type": "object"])
        let context = Context(
            systemPrompt: "Be concise.",
            messages: [.user(UserMessage(text: "hi"))],
            tools: [tool]
        )

        for id in [
            "anthropic.claude-opus-5",
            "us.anthropic.claude-sonnet-5-5",
            "anthropic.claude-haiku-5-5",
            "anthropic.claude-fable-5",
            "anthropic.claude-opus-4-8",
        ] {
            var m = Self.model
            m.id = id
            m.name = id
            let client = await Self.send(
                model: m,
                options: StreamOptions(cacheRetention: .long),
                context: context
            )
            let json = try Self.decode(client)
            let sysCache = (json["system"] as? [[String: Any]] ?? [])
                .compactMap { $0["cachePoint"] as? [String: Any] }
            #expect(sysCache.count == 1)
            #expect(sysCache.first?["type"] as? String == "default")
            #expect(sysCache.first?["ttl"] as? String == "1h")

            let toolEntries = (json["toolConfig"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
            #expect(toolEntries.count == 2)
            let toolCache = toolEntries.last?["cachePoint"] as? [String: Any]
            #expect(toolCache?["type"] as? String == "default")
            #expect(toolCache?["ttl"] as? String == "1h")
        }

        // Amazon Nova supports system & message cache points with default TTL only (no 1h TTL, no tool cachePoint).
        for id in ["amazon.nova-pro-v1:0", "us.amazon.nova-2-lite-v1:0"] {
            var nova = Self.model
            nova.id = id
            nova.name = "Nova"
            let client = await Self.send(
                model: nova,
                options: StreamOptions(cacheRetention: .long),
                context: context
            )
            let json = try Self.decode(client)
            let sysCache = (json["system"] as? [[String: Any]] ?? [])
                .compactMap { $0["cachePoint"] as? [String: Any] }
            #expect(sysCache.count == 1)
            #expect(sysCache.first?["type"] as? String == "default")
            #expect(sysCache.first?["ttl"] == nil)

            let msgCache = ((json["messages"] as? [[String: Any]] ?? []).last?["content"] as? [[String: Any]] ?? [])
                .compactMap { $0["cachePoint"] as? [String: Any] }
            #expect(msgCache.count == 1)
            #expect(msgCache.first?["ttl"] == nil)

            let toolEntries = (json["toolConfig"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []
            #expect(toolEntries.count == 1)
            #expect(toolEntries.allSatisfy { $0["cachePoint"] == nil })
        }
    }

    @Test("consecutive tool results are grouped into one user message")
    func consecutiveToolResultsGrouped() async throws {
        let assistant = AssistantMessage(
            content: [
                .toolCall(ToolCall(id: "call.1|raw", name: "first", arguments: ["x": 1])),
                .toolCall(ToolCall(id: "call.2|raw", name: "second", arguments: ["y": 2])),
            ],
            api: "bedrock-converse-stream",
            provider: "amazon-bedrock",
            model: Self.model.id,
            stopReason: .toolUse
        )
        let context = Context(messages: [
            .user(UserMessage(text: "run tools")),
            .assistant(assistant),
            .toolResult(ToolResultMessage(
                toolCallId: "call.1|raw",
                toolName: "first",
                content: [.text(TextContent(text: "one"))]
            )),
            .toolResult(ToolResultMessage(
                toolCallId: "call.2|raw",
                toolName: "second",
                content: [.text(TextContent(text: "two"))],
                isError: true
            )),
        ])
        let client = await Self.send(model: Self.model, options: nil, context: context)
        let json = try Self.decode(client)
        let messages = json["messages"] as? [[String: Any]] ?? []
        #expect(messages.count == 3)
        #expect(messages.last?["role"] as? String == "user")
        let content = messages.last?["content"] as? [[String: Any]] ?? []
        let toolResults = content.compactMap { $0["toolResult"] as? [String: Any] }
        #expect(toolResults.count == 2)
        let first = toolResults.first
        let second = toolResults.last
        #expect(first?["toolUseId"] as? String == "call_1_raw")
        #expect(first?["status"] as? String == "success")
        #expect(second?["toolUseId"] as? String == "call_2_raw")
        #expect(second?["status"] as? String == "error")
    }

    @Test("bearer token auth sends Authorization: Bearer and skips SigV4")
    func bearerAuth() async throws {
        let client = ByteStubClient(body: Self.endFrames())
        let provider = BedrockProvider(
            client: client,
            region: "us-east-1",
            environment: ["AWS_BEARER_TOKEN_BEDROCK": "abc123"],
            resolveProfileFiles: false,
            // No IAM creds available — bearer path must not require them.
            credentialsProvider: { nil }
        )
        _ = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        for _ in 0..<200 where client.lastRequest == nil {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let h = client.lastRequest?.headers ?? [:]
        #expect(h["authorization"] == "Bearer abc123")
        // SigV4-only headers must be absent.
        #expect(h["x-amz-date"] == nil)
        #expect(h["x-amz-content-sha256"] == nil)
    }

    @Test("EU model id with ARN routes to the EU endpoint host")
    func euRegionRouting() async throws {
        var euModel = Self.model
        euModel.id = "arn:aws:bedrock:eu-west-1:1:inference-profile/anthropic.claude-sonnet-4"
        let client = await Self.send(model: euModel, options: nil)
        let url = client.lastRequest?.url.absoluteString ?? ""
        #expect(url.contains("bedrock-runtime.eu-west-1.amazonaws.com"))
    }

    @Test("thinking is injected for Claude models")
    func thinkingForClaude() async throws {
        var m = Self.model
        m.reasoning = true
        let client = await Self.send(model: m, options: StreamOptions(reasoning: .high))
        let json = try Self.decode(client)
        let extras = json["additionalModelRequestFields"] as? [String: Any]
        let thinking = extras?["thinking"] as? [String: Any]
        #expect(thinking?["type"] as? String == "enabled")
    }

    @Test("thinking is NOT injected for non-Claude models")
    func thinkingGatedForNonClaude() async throws {
        var nova = Self.model
        nova.id = "amazon.nova-pro-v1:0"
        nova.reasoning = true
        let client = await Self.send(model: nova, options: StreamOptions(reasoning: .high))
        let json = try Self.decode(client)
        #expect(json["additionalModelRequestFields"] == nil)
    }

    @Test("thinking is NOT injected when model.reasoning is false")
    func thinkingGatedOnModelReasoning() async throws {
        // Self.model has reasoning = false by default.
        let client = await Self.send(model: Self.model, options: StreamOptions(reasoning: .high))
        let json = try Self.decode(client)
        #expect(json["additionalModelRequestFields"] == nil)
    }

    @Test("non-adaptive Claude: enabled thinking with per-level default budget + interleaved beta")
    func nonAdaptiveThinkingDefaults() async throws {
        var m = Self.model              // claude-sonnet-4 (non-adaptive)
        m.reasoning = true
        let client = await Self.send(model: m, options: StreamOptions(reasoning: .medium))
        let extras = try Self.decode(client)["additionalModelRequestFields"] as? [String: Any]
        let thinking = extras?["thinking"] as? [String: Any]
        #expect(thinking?["type"] as? String == "enabled")
        #expect(thinking?["budget_tokens"] as? Int == 8192)        // medium default
        #expect(thinking?["display"] as? String == "summarized")
        #expect(extras?["anthropic_beta"] as? [String] == ["interleaved-thinking-2025-05-14"])
    }

    @Test("adaptive Claude: adaptive thinking + output_config effort, no budget/beta")
    func adaptiveThinkingEffort() async throws {
        var m = Self.model
        m.id = "anthropic.claude-opus-4-8-v1:0"
        m.name = "claude-opus-4-8"
        m.reasoning = true
        let client = await Self.send(model: m, options: StreamOptions(reasoning: .xhigh))
        let extras = try Self.decode(client)["additionalModelRequestFields"] as? [String: Any]
        let thinking = extras?["thinking"] as? [String: Any]
        #expect(thinking?["type"] as? String == "adaptive")
        #expect(thinking?["budget_tokens"] == nil)
        let oc = extras?["output_config"] as? [String: Any]
        #expect(oc?["effort"] as? String == "xhigh")              // opus-4-8 supports native xhigh
        #expect(extras?["anthropic_beta"] == nil)
    }

    // Claude from 4.6 on answers a budget with 400 "claude-opus-5-5 requires
    // adaptive thinking" (magpie 72fd0cb4); the catalog's ids for Opus 5 and
    // 5.5 on Bedrock used to fall to the budget branch.
    @Test("Opus 5.x and Sonnet 5.6 think adaptively, under every Bedrock spelling of the id",
          arguments: ["anthropic.claude-opus-5-5", "global.anthropic.claude-opus-5-5",
                      "us.anthropic.claude-opus-5", "au.anthropic.claude-opus-5",
                      "global.anthropic.claude-opus-5-6", "us.anthropic.claude-sonnet-5-6"])
    func opus5ThinksAdaptively(id: String) async throws {
        var m = Self.model
        m.id = id
        m.name = "Claude Opus"
        m.reasoning = true
        m.thinkingLevelMap = ["max": "max", "xhigh": "xhigh"]
        let client = await Self.send(model: m, options: StreamOptions(reasoning: .medium))
        let extras = try Self.decode(client)["additionalModelRequestFields"] as? [String: Any]
        let thinking = extras?["thinking"] as? [String: Any]
        #expect(thinking?["type"] as? String == "adaptive")
        #expect(thinking?["budget_tokens"] == nil)
        #expect((extras?["output_config"] as? [String: Any])?["effort"] as? String == "medium")
        #expect(extras?["anthropic_beta"] == nil)
    }

    @Test("Opus 4.5 keeps its thinking budget")
    func opus45KeepsBudget() async throws {
        var m = Self.model
        m.id = "anthropic.claude-opus-4-5-20251101-v1:0"
        m.name = "Claude Opus 4.5"
        m.reasoning = true
        let client = await Self.send(model: m, options: StreamOptions(reasoning: .medium))
        let extras = try Self.decode(client)["additionalModelRequestFields"] as? [String: Any]
        #expect((extras?["thinking"] as? [String: Any])?["type"] as? String == "enabled")
    }

    // Claude answers a root union with 400 "input_schema does not support
    // oneOf, allOf, or anyOf at the top level", on Bedrock as elsewhere.
    @Test("a Claude tool whose schema is a union at its root is sent with an object root")
    func claudeToolRootUnionFolded() async throws {
        let union: JSONValue = .object(["anyOf": .array([
            .object(["type": .string("object"),
                     "properties": .object(["path": .object(["type": .string("string")])]),
                     "required": .array([.string("path")])]),
            .object(["type": .string("object"),
                     "properties": .object(["url": .object(["type": .string("string")])]),
                     "required": .array([.string("url")])]),
        ])])
        let context = Context(messages: [.user(UserMessage(text: "hi"))],
                              tools: [Tool(name: "open", description: "Open it.", parameters: union)])
        func schema(_ model: Model) async throws -> [String: Any]? {
            let json = try Self.decode(await Self.send(model: model, options: nil, context: context))
            let tools = (json["toolConfig"] as? [String: Any])?["tools"] as? [[String: Any]]
            let spec = tools?.first?["toolSpec"] as? [String: Any]
            return (spec?["inputSchema"] as? [String: Any])?["json"] as? [String: Any]
        }
        let claude = try #require(try await schema(Self.model))
        #expect(claude["anyOf"] == nil)
        #expect(claude["type"] as? String == "object")
        #expect(Set((claude["properties"] as? [String: Any] ?? [:]).keys) == ["path", "url"])

        // Another vendor's model is sent the schema as the tool wrote it.
        var nova = Self.model
        nova.id = "amazon.nova-pro-v1:0"
        nova.name = "Nova Pro"
        #expect(try await schema(nova)?["anyOf"] != nil)
    }

    @Test("temperature and a forced tool choice are withheld from the Claude models that refuse them", arguments: [
        ("us.anthropic.claude-opus-5-6-v1:0", true, true),
        ("anthropic.claude-sonnet-5-5", true, true),
        ("global.anthropic.claude-fable-5-1", true, true),
        ("us.anthropic.claude-opus-5", true, false),
        ("us.anthropic.claude-sonnet-4-5-20250929-v1:0", false, false),
        ("amazon.nova-pro-v1:0", false, false),
    ])
    func refusedClaudeParameters(id: String, noTemperature: Bool, noForcedChoice: Bool) async throws {
        var m = Self.model
        m.id = id
        let context = Context(messages: [.user(UserMessage(text: "hi"))],
                              tools: [Tool(name: "yield", description: "Yield.", parameters: .object(["type": .string("object")]))])
        for (choice, key) in [(ToolChoice.tool(name: "yield"), "tool"), (.required, "any")] {
            let options = StreamOptions(temperature: 0.5, toolChoice: choice)
            let json = try Self.decode(await Self.send(model: m, options: options, context: context))
            let temperature = (json["inferenceConfig"] as? [String: Any])?["temperature"] as? Double
            #expect(temperature == (noTemperature ? nil : 0.5))
            let sent = (json["toolConfig"] as? [String: Any])?["toolChoice"] as? [String: Any]
            #expect(sent.map { Array($0.keys) } == [noForcedChoice ? "auto" : key])
        }
    }

    @Test("GovCloud target suppresses thinking.display")
    func govCloudSuppressesDisplay() async throws {
        var m = Self.model
        m.id = "arn:aws-us-gov:bedrock:us-gov-west-1:1:inference-profile/anthropic.claude-sonnet-4"
        m.reasoning = true
        let client = await Self.send(model: m, options: StreamOptions(reasoning: .medium))
        let extras = try Self.decode(client)["additionalModelRequestFields"] as? [String: Any]
        let thinking = extras?["thinking"] as? [String: Any]
        #expect(thinking?["display"] == nil)
    }

    /// Drives a stream against the given frames and returns the final message.
    private static func drive(frames body: Data, env: [String: String] = [:]) async -> AssistantMessage? {
        let client = ByteStubClient(body: body)
        let provider = BedrockProvider(
            client: client,
            region: "us-east-1",
            environment: env,
            resolveProfileFiles: false,
            credentialsProvider: { AWSSigV4.Credentials(accessKeyId: "k", secretAccessKey: "s") }
        )
        let out = provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        )
        return await out.result()
    }

    @Test("unknown stopReason maps to .error and surfaces the raw reason")
    func stopReasonUnknownIsError() async throws {
        let body = Self.frames([
            ("messageStart", "{\"role\":\"assistant\"}"),
            ("messageStop", "{\"stopReason\":\"guardrail_intervened\"}"),
        ])
        let final = await Self.drive(frames: body)
        #expect(final?.stopReason == .error)
        #expect(final?.errorMessage == "guardrail_intervened")
    }

    @Test("model_context_window_exceeded remains a classifiable input error")
    func stopReasonContextWindowIsInputError() async throws {
        let body = Self.frames([
            ("messageStart", "{\"role\":\"assistant\"}"),
            ("messageStop", "{\"stopReason\":\"model_context_window_exceeded\"}"),
        ])
        let final = await Self.drive(frames: body)
        #expect(final?.stopReason == .error)
        #expect(final?.errorMessage == "model_context_window_exceeded")
    }

    @Test("totalTokens prefers upstream value")
    func usagePrefersUpstreamTotal() async throws {
        let body = Self.frames([
            ("messageStart", "{\"role\":\"assistant\"}"),
            ("metadata", "{\"usage\":{\"inputTokens\":10,\"outputTokens\":20,\"cacheReadInputTokens\":5,\"totalTokens\":99}}"),
            ("messageStop", "{\"stopReason\":\"end_turn\"}"),
        ])
        let final = await Self.drive(frames: body)
        #expect(final?.usage.totalTokens == 99)
        #expect(final?.usage.cacheRead == 5)
    }

    @Test("totalTokens falls back to input+output, excluding cache")
    func usageFallbackExcludesCache() async throws {
        let body = Self.frames([
            ("messageStart", "{\"role\":\"assistant\"}"),
            ("metadata", "{\"usage\":{\"inputTokens\":10,\"outputTokens\":20,\"cacheReadInputTokens\":5,\"cacheWriteInputTokens\":7}}"),
            ("messageStop", "{\"stopReason\":\"end_turn\"}"),
        ])
        let final = await Self.drive(frames: body)
        #expect(final?.usage.totalTokens == 30)   // NOT 42
    }

    @Test("AWS_BEDROCK_SKIP_AUTH=1 overrides bearer and signs with dummy SigV4")
    func skipAuthBeatsBearer() async throws {
        let client = ByteStubClient(body: Self.endFrames())
        let provider = BedrockProvider(
            client: client, region: "us-east-1",
            environment: ["AWS_BEARER_TOKEN_BEDROCK": "abc", "AWS_BEDROCK_SKIP_AUTH": "1"],
            resolveProfileFiles: false,
            credentialsProvider: { nil })
        _ = provider.stream(model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]), options: nil)
        for _ in 0..<200 where client.lastRequest == nil { try? await Task.sleep(nanoseconds: 5_000_000) }
        let h = client.lastRequest?.headers ?? [:]
        #expect(h["authorization"]?.hasPrefix("Bearer") != true)   // not bearer
        #expect(h["authorization"]?.contains("SignedHeaders=") == true)  // dummy SigV4
        #expect(h["x-amz-date"] != nil)
    }

    @Test("custom headers are signed and reserved ones are dropped")
    func customHeadersSigned() async throws {
        let client = await Self.send(
            model: Self.model,
            options: StreamOptions(headers: [
                "x-custom": "v1",
                "authorization": "attacker",
                "host": "evil.example",
                "x-amz-date": "tampered",
            ])
        )
        let h = client.lastRequest?.headers ?? [:]
        // Custom header survives and is part of the (signed) set.
        #expect(h["x-custom"] == "v1")
        // Reserved headers can't be clobbered by the caller.
        #expect(h["authorization"] != "attacker")
        #expect(h["host"] != "evil.example")
        #expect(h["x-amz-date"] != "tampered")
        // The signature must cover our custom header.
        let signed = h["authorization"] ?? ""
        #expect(signed.contains("SignedHeaders="))
        #expect(signed.contains("x-custom"))
    }

    @Test("Bedrock redactedContent decodes across chunks and replays verbatim, and signature-only thinking survives")
    func redactedContentAndSignatureOnlyThinkingRoundTrip() async throws {
        let chunk1 = Data("hello ".utf8).base64EncodedString()
        let chunk2 = Data("secret".utf8).base64EncodedString()
        let expected = Data("hello secret".utf8).base64EncodedString()
        let wire = Self.frames([
            ("messageStart", #"{"role":"assistant"}"#),
            ("contentBlockDelta", #"{"contentBlockIndex":0,"delta":{"reasoningContent":{"redactedContent":"\#(chunk1)"}}}"#),
            ("contentBlockDelta", #"{"contentBlockIndex":0,"delta":{"reasoningContent":{"redactedContent":"\#(chunk2)"}}}"#),
            ("contentBlockStop", #"{"contentBlockIndex":0}"#),
            ("messageStop", #"{"stopReason":"end_turn"}"#),
        ])

        let client = ByteStubClient(body: wire)
        let provider = BedrockProvider(
            client: client, region: "us-east-1", environment: [:], resolveProfileFiles: false,
            credentialsProvider: { AWSSigV4.Credentials(accessKeyId: "k", secretAccessKey: "s") }
        )
        let first = await provider.stream(
            model: Self.model,
            context: Context(messages: [.user(UserMessage(text: "hi"))]),
            options: nil
        ).result()
        #expect(first.content == [.thinking(ThinkingContent(
            thinking: "[Reasoning redacted]",
            thinkingSignature: expected,
            redacted: true
        ))])

        let sigOnly = AssistantMessage(
            content: [
                .thinking(ThinkingContent(thinking: "[Reasoning redacted]", thinkingSignature: expected, redacted: true)),
                .thinking(ThinkingContent(thinking: "", thinkingSignature: "omitted-sig")),
                .text(TextContent(text: "done")),
            ],
            api: Self.model.api,
            provider: Self.model.provider,
            model: Self.model.id
        )
        let replayClient = ByteStubClient(body: Self.endFrames())
        let replayProvider = BedrockProvider(
            client: replayClient, region: "us-east-1", environment: [:], resolveProfileFiles: false,
            credentialsProvider: { AWSSigV4.Credentials(accessKeyId: "k", secretAccessKey: "s") }
        )
        _ = await replayProvider.stream(
            model: Self.model,
            context: Context(messages: [
                .user(UserMessage(text: "hi")),
                .assistant(sigOnly),
                .user(UserMessage(text: "next")),
            ]),
            options: nil
        ).result()

        let data = try #require(replayClient.lastRequest?.body)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])
        let asst = try #require(messages.first { ($0["role"] as? String) == "assistant" })
        let content = try #require(asst["content"] as? [[String: Any]])
        #expect(content.count == 3)
        let rc0 = try #require(content[0]["reasoningContent"] as? [String: Any])
        #expect(rc0["redactedContent"] as? String == expected)
        let rc1 = try #require(content[1]["reasoningContent"] as? [String: Any])
        let rt1 = try #require(rc1["reasoningText"] as? [String: Any])
        #expect(rt1["signature"] as? String == "omitted-sig")
        #expect(content[2]["text"] as? String == "done")
    }

    @Test("Bedrock supportsReasoningReplay: false drops prior assistant reasoning on replay")
    func supportsReasoningReplayFalseDropsThinking() async throws {
        let kimi = try #require(ModelsCatalog.model(provider: "amazon-bedrock", id: "global.moonshotai.kimi-k3.1"))
        #expect(kimi.compat?.supportsReasoningReplay == false)

        let turn = AssistantMessage(
            content: [
                .thinking(ThinkingContent(thinking: "I should read it.")),
                .toolCall(ToolCall(id: "tool-1", name: "read", arguments: .object(["path": .string("a.txt")]))),
            ],
            api: kimi.api,
            provider: kimi.provider,
            model: kimi.id
        )
        let messages: [Message] = [
            .user(UserMessage(text: "read a.txt")),
            .assistant(turn),
            .toolResult(ToolResultMessage(toolCallId: "tool-1", toolName: "read", content: [.text(TextContent(text: "ok"))], isError: false)),
        ]

        let client = ByteStubClient(body: Self.endFrames())
        let provider = BedrockProvider(
            client: client, region: "us-east-1", environment: [:], resolveProfileFiles: false,
            credentialsProvider: { AWSSigV4.Credentials(accessKeyId: "k", secretAccessKey: "s") }
        )
        _ = await provider.stream(model: kimi, context: Context(messages: messages), options: nil).result()

        let data = try #require(client.lastRequest?.body)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let encoded = try #require(body["messages"] as? [[String: Any]])
        let asst = try #require(encoded.first { ($0["role"] as? String) == "assistant" })
        let content = try #require(asst["content"] as? [[String: Any]])
        #expect(content.count == 1)
        #expect(content[0]["reasoningContent"] == nil)
        #expect(content[0]["toolUse"] != nil)
    }
}
