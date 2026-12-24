import Foundation
import KWWKAI
import NIOConcurrencyHelpers

// MARK: - Ranking

/// A tool as the ranker sees it: its name and searchable text.
public struct ToolSearchDocument: Sendable, Hashable {
    public var name: String
    public var text: String

    public init(name: String, text: String) {
        self.name = name
        self.text = text
    }

    /// Search text of a tool: the name, the name with `_` as spaces, the
    /// description, and schema property names and descriptions.
    public init(tool: AgentTool) {
        var parts = [tool.name, tool.name.replacingOccurrences(of: "_", with: " "), tool.description]
        Self.appendSchemaText(tool.parameters, to: &parts)
        self.init(
            name: tool.name,
            text: parts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: " ")
        )
    }

    private static func appendSchemaText(_ schema: JSONValue, to parts: inout [String]) {
        guard case .object(let object) = schema else { return }
        if case .string(let description)? = object["description"] { parts.append(description) }
        if case .object(let properties)? = object["properties"] {
            for name in properties.keys.sorted() {
                parts.append(name)
                if let property = properties[name] { appendSchemaText(property, to: &parts) }
            }
        }
        if let items = object["items"] { appendSchemaText(items, to: &parts) }
        for key in ["anyOf", "oneOf", "allOf"] {
            if case .array(let variants)? = object[key] {
                for variant in variants { appendSchemaText(variant, to: &parts) }
            }
        }
    }
}

/// Okapi BM25 over tool metadata, ported from pi's tool-search extension.
/// Ties keep document order.
public struct ToolSearchRanker: Sendable {
    /// Default minimum BM25 score relative to the top match (`0...1`).
    /// Drops weak tail hits (for example, unrelated `list_*` tools that only
    /// match a generic verb in `"list schedules"`).
    public static let defaultMinRelativeScore: Double = 0.45

    public var k1: Double
    public var b: Double
    /// Minimum BM25 score relative to the highest-scoring match (`0...1`).
    /// `0` disables relative-score filtering.
    public var minRelativeScore: Double

    public init(
        k1: Double = 1.2,
        b: Double = 0.75,
        minRelativeScore: Double = Self.defaultMinRelativeScore
    ) {
        self.k1 = k1
        self.b = b
        self.minRelativeScore = min(max(minRelativeScore, 0), 1)
    }

    public struct Match: Sendable, Hashable {
        public var name: String
        public var score: Double
    }

    public func rank(query: String, documents: [ToolSearchDocument], limit: Int) -> [Match] {
        var seen = Set<String>()
        let queryTerms = Self.tokenize(query).filter { seen.insert($0).inserted }
        guard !queryTerms.isEmpty, !documents.isEmpty, limit > 0 else { return [] }
        let termCounts: [[String: Int]] = documents.map { document in
            Self.tokenize(document.text).reduce(into: [:]) { $0[$1, default: 0] += 1 }
        }
        let lengths = termCounts.map { $0.values.reduce(0, +) }
        let total = lengths.reduce(0, +)
        let averageLength = total > 0 ? Double(total) / Double(documents.count) : 1
        let documentCount = Double(documents.count)
        var idf: [String: Double] = [:]
        for term in queryTerms {
            let frequency = Double(termCounts.filter { $0[term] != nil }.count)
            idf[term] = log(1 + (documentCount - frequency + 0.5) / (frequency + 0.5))
        }
        var matches: [(index: Int, match: Match)] = []
        for (index, document) in documents.enumerated() {
            var score = 0.0
            let norm = k1 * (1 - b + b * Double(lengths[index]) / averageLength)
            for term in queryTerms {
                guard let count = termCounts[index][term] else { continue }
                let tf = Double(count)
                score += (idf[term] ?? 0) * (tf * (k1 + 1)) / (tf + norm)
            }
            if score > 0 { matches.append((index, Match(name: document.name, score: score))) }
        }
        let sorted = matches.sorted {
            $0.match.score != $1.match.score ? $0.match.score > $1.match.score : $0.index < $1.index
        }
        guard let topScore = sorted.first?.match.score else { return [] }
        let cutoff = minRelativeScore > 0 ? topScore * minRelativeScore : 0
        return sorted
            .filter { $0.match.score >= cutoff }
            .prefix(limit)
            .map(\.match)
    }

    private static let stopWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "by", "for", "from", "in",
        "is", "it", "of", "on", "or", "that", "the", "this", "to", "with",
    ]

    /// Lowercase terms, split at camelCase boundaries and non-alphanumerics,
    /// without stop words, naively singularized.
    static func tokenize(_ text: String) -> [String] {
        var terms: [String] = []
        var current = ""
        var previous: Character?
        let characters = Array(text)
        func flush() {
            if !current.isEmpty {
                let term = current.lowercased()
                if !stopWords.contains(term) { terms.append(stem(term)) }
            }
            current = ""
        }
        for (index, character) in characters.enumerated() {
            guard character.isASCII, character.isLetter || character.isNumber else {
                flush()
                previous = nil
                continue
            }
            if let previous, character.isUppercase {
                let next = index + 1 < characters.count ? characters[index + 1] : nil
                // "fooBar" -> foo|Bar, "HTTPServer" -> HTTP|Server.
                if previous.isLowercase || previous.isNumber
                    || (previous.isUppercase && (next?.isLowercase ?? false)) {
                    flush()
                }
            }
            current.append(character)
            previous = character
        }
        flush()
        return terms
    }

    /// Naive singular form, so `issues` matches `issue`.
    static func stem(_ term: String) -> String {
        if term.count > 4, term.hasSuffix("ies") { return String(term.dropLast(3)) + "y" }
        if term.count > 4, ["ches", "shes", "sses", "xes", "zes"].contains(where: { term.hasSuffix($0) }) {
            return String(term.dropLast(2))
        }
        if term.count > 3, term.hasSuffix("s"), !term.hasSuffix("ss") { return String(term.dropLast()) }
        return term
    }
}

// MARK: - Catalog

/// A source of deferred tools that cannot provide them right now (e.g. an
/// MCP server that is not connected), as `tool_search` reports it.
public struct ToolSourceStatus: Sendable, Hashable {
    public var name: String
    /// Short reason, e.g. "requires authorization".
    public var reason: String

    public init(name: String, reason: String) {
        self.name = name
        self.reason = reason
    }
}

/// How a bound ``ToolCatalog`` exposes deferred tools to the model.
public enum ToolCatalogExposureMode: Sendable, Hashable {
    /// Load matched tools into the agent's top-level `tools` array for subsequent
    /// requests. Preserves prompt caches only when the model supports in-place
    /// mid-conversation tool declarations (``Model/supportsInPlaceToolChanges``).
    case dynamic
    /// Keep the top-level `tools` array static: expose `tool_search` (returning
    /// descriptions and parameter schemas) plus a fixed `call_tool` proxy
    /// (`{ name, arguments }`) that validates and runs any visible deferred tool
    /// without mutating `tools` or invalidating prompt caches.
    case staticProxy
    /// Use ``dynamic`` when ``Model/supportsInPlaceToolChanges`` is true and
    /// ``staticProxy`` otherwise (e.g. AirRelay `claude`/`agy`, OpenRouter,
    /// Chat Completions, Magpie, custom endpoints).
    case automatic
}

/// Deferred tools, such as MCP server tools, hidden from the model until
/// `tool_search` loads them (or discovered via `tool_search` and invoked via
/// `call_tool` in static-proxy mode).
///
/// Bound to an agent (``bind(to:)``), the catalog adds `tool_search` (and
/// either its loaded tools or `call_tool`, depending on ``exposureMode`` and
/// the active model) to every provider request, and its `instructions` to the
/// system prompt; the agent loop records each tool change in the transcript.
/// The agent's own `AgentState.tools` are never touched. Subagents that may
/// mutate get a ``makeChild()``: same registered tools and ``exposureMode``,
/// their own loaded set.
///
/// A loaded tool that stops being registered (its source went away) is
/// unloaded; registering it again makes it searchable, not loaded.
public final class ToolCatalog: Sendable {
    /// What a catalog shares with its children.
    private final class Registry: Sendable {
        struct State {
            var tools: [AgentTool] = []
            var instructions: String?
            /// Bumped by every `setTools`.
            var epoch: UInt64 = 0
            /// The epoch at which a name was last removed from `tools`.
            var removedAt: [String: UInt64] = [:]
        }

        let state: NIOLockedValueBox<State>
        let owns: @Sendable (String) -> Bool
        let prepare: @Sendable (CancellationHandle?) async -> Void
        let unavailable: @Sendable () async -> [ToolSourceStatus]
        let childFilter: (@Sendable (String) -> Bool)?
        let exposureMode: ToolCatalogExposureMode

        init(
            instructions: String?,
            owns: @escaping @Sendable (String) -> Bool,
            prepare: @escaping @Sendable (CancellationHandle?) async -> Void,
            unavailable: @escaping @Sendable () async -> [ToolSourceStatus],
            childFilter: (@Sendable (String) -> Bool)?,
            exposureMode: ToolCatalogExposureMode
        ) {
            self.state = NIOLockedValueBox(State(instructions: instructions))
            self.owns = owns
            self.prepare = prepare
            self.unavailable = unavailable
            self.childFilter = childFilter
            self.exposureMode = exposureMode
        }
    }

    private struct Loaded {
        var name: String
        /// Registry epoch when it was loaded.
        var epoch: UInt64
    }

    private struct State {
        /// Loaded tools, in load order.
        var loaded: [Loaded] = []
        /// Definitions of loaded tools that are not registered (yet), restored
        /// from a transcript: a server that is still connecting must not make a
        /// resumed session lose its tools.
        var restored: [String: Tool] = [:]

        /// Drop loaded entries whose tool was unregistered after they loaded.
        mutating func pruneRemoved(removedAt: [String: UInt64]) {
            var pruned: [String] = []
            loaded.removeAll { entry in
                guard let removed = removedAt[entry.name], removed > entry.epoch else { return false }
                pruned.append(entry.name)
                return true
            }
            for name in pruned { restored.removeValue(forKey: name) }
        }
    }

    private let registry: Registry
    private let parentInstructions: String?
    private let toolFilter: (@Sendable (String) -> Bool)?
    private let state = NIOLockedValueBox(State())
    private let directToolNamesProvider = NIOLockedValueBox<(@Sendable () -> [String])?>(nil)

    /// - Parameters:
    ///   - instructions: System-prompt text describing where the deferred
    ///     tools come from (e.g. the MCP servers). Added to the system prompt
    ///     of every agent the catalog is bound to, including children.
    ///   - parentInstructions: System-prompt text added only to this root
    ///     catalog (not children created by ``makeChild()``), kept intact across
    ///     ``setInstructions(_:)`` updates. Use this for parent-only deferred
    ///     built-in tool directories.
    ///   - owns: Names that belong to this catalog even before they are
    ///     registered, so ``restore(from:)`` keeps them (e.g. `mcp__` names).
    ///   - prepare: Awaited before searching and before a restored tool runs,
    ///     e.g. to wait for MCP servers that are still connecting.
    ///   - unavailableSources: Sources that cannot provide tools right now;
    ///     `tool_search` names them when it finds fewer tools than asked for.
    ///   - childFilter: Optional predicate limiting which registered tool names
    ///     children created by ``makeChild()`` can see, search, or restore.
    ///     `nil` exposes every registered tool to children.
    ///   - exposureMode: Whether deferred tools are loaded into the top-level
    ///     `tools` list (``ToolCatalogExposureMode/dynamic``), invoked through
    ///     a static `call_tool` proxy (``ToolCatalogExposureMode/staticProxy``),
    ///     or chosen per model (``ToolCatalogExposureMode/automatic``).
    ///     Defaults to ``ToolCatalogExposureMode/dynamic``.
    public convenience init(
        instructions: String? = nil,
        parentInstructions: String? = nil,
        owns: @escaping @Sendable (String) -> Bool = { _ in false },
        prepare: @escaping @Sendable (CancellationHandle?) async -> Void = { _ in },
        unavailableSources: @escaping @Sendable () async -> [ToolSourceStatus] = { [] },
        childFilter: (@Sendable (String) -> Bool)? = nil,
        exposureMode: ToolCatalogExposureMode = .dynamic
    ) {
        self.init(
            registry: Registry(
                instructions: instructions,
                owns: owns,
                prepare: prepare,
                unavailable: unavailableSources,
                childFilter: childFilter,
                exposureMode: exposureMode
            ),
            parentInstructions: parentInstructions,
            toolFilter: nil
        )
    }

    private init(
        registry: Registry,
        parentInstructions: String?,
        toolFilter: (@Sendable (String) -> Bool)?
    ) {
        self.registry = registry
        self.parentInstructions = parentInstructions
        self.toolFilter = toolFilter
    }

    /// A catalog sharing this one's registered tools (filtered by `childFilter`
    /// when configured), with nothing loaded and without `parentInstructions`.
    public func makeChild() -> ToolCatalog {
        ToolCatalog(
            registry: registry,
            parentInstructions: nil,
            toolFilter: toolFilter ?? registry.childFilter
        )
    }

    /// System-prompt text about the deferred tools. Combines `parentInstructions`
    /// (on the root catalog only) with the shared dynamic instructions.
    public var instructions: String? {
        let shared = registry.state.withLockedValue { $0.instructions }
        let parts = [parentInstructions, shared]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// Replace the shared dynamic instructions. Takes effect on the next
    /// request of every bound agent, which changes the system prompt: call it
    /// when that cost is acceptable. Preserves `parentInstructions`.
    public func setInstructions(_ instructions: String?) {
        registry.state.withLockedValue { $0.instructions = instructions }
    }

    /// Feed `agent` this catalog's `tool_search`, loaded tools and instructions.
    public func bind(to agent: Agent) {
        agent.state.toolCatalog = self
        setDirectToolNamesProvider { [weak agentState = agent.state] in
            agentState?.tools.map(\.name) ?? []
        }
    }

    /// Supply the live direct (always-exposed) tool names so `call_tool` can
    /// tell the model when it accidentally wrapped a direct tool name or
    /// misspelled one.
    public func setDirectToolNamesProvider(_ provider: (@Sendable () -> [String])?) {
        directToolNamesProvider.withLockedValue { $0 = provider }
    }

    /// Current direct tool names visible on the bound agent, if known.
    public func directToolNames() -> [String] {
        directToolNamesProvider.withLockedValue { $0 }?() ?? []
    }

    /// The exposure policy configured on this catalog (shared with children).
    public var exposureMode: ToolCatalogExposureMode {
        registry.exposureMode
    }

    /// Whether this catalog should expose deferred tools via static
    /// `tool_search` + `call_tool` rather than mutating the top-level `tools`
    /// array for `model`.
    public func usesStaticProxy(for model: Model) -> Bool {
        switch registry.exposureMode {
        case .dynamic: return false
        case .staticProxy: return true
        case .automatic: return !model.supportsInPlaceToolChanges
        }
    }

    /// The `tool_search` tool of this catalog (dynamic-loading mode).
    public var searchTool: AgentTool {
        makeToolSearchTool(catalog: self)
    }

    /// The `tool_search` tool of this catalog for static-proxy mode (returns
    /// matching schemas without mutating the loaded tool set).
    public var staticProxySearchTool: AgentTool {
        makeStaticProxyToolSearchTool(catalog: self)
    }

    /// The `call_tool` proxy of this catalog for static-proxy mode.
    public var staticProxyCallTool: AgentTool {
        makeCallDeferredTool(catalog: self)
    }

    /// Replace the registered tools (for this catalog and its children).
    /// Loaded tools that are no longer registered are unloaded.
    public func setTools(_ tools: [AgentTool]) {
        registry.state.withLockedValue { state in
            state.epoch &+= 1
            let names = Set(tools.map(\.name))
            for old in state.tools where !names.contains(old.name) {
                state.removedAt[old.name] = state.epoch
            }
            state.tools = tools
        }
    }

    /// Every registered tool visible to this catalog, loaded or not.
    public var registeredTools: [AgentTool] {
        let all = registry.state.withLockedValue { $0.tools }
        guard let toolFilter else { return all }
        return all.filter { toolFilter($0.name) }
    }

    private func permits(_ name: String) -> Bool {
        toolFilter?(name) ?? true
    }

    private var registryState: (tools: [AgentTool], epoch: UInt64, removedAt: [String: UInt64]) {
        let raw = registry.state.withLockedValue { ($0.tools, $0.epoch, $0.removedAt) }
        guard let toolFilter else { return raw }
        return (raw.0.filter { toolFilter($0.name) }, raw.1, raw.2)
    }

    /// Make the loaded tools exactly the catalog tools `messages` declares,
    /// as when a session starts, resumes or is replaced.
    public func restore(from messages: [Message]) {
        let shared = registryState
        let registered = Set(shared.tools.map(\.name))
        let tools = TranscriptTools.currentTools(in: messages).filter {
            permits($0.name) && (registered.contains($0.name) || registry.owns($0.name))
        }
        state.withLockedValue { state in
            state.loaded = tools.map { Loaded(name: $0.name, epoch: shared.epoch) }
            state.restored = Dictionary(tools.map { ($0.name, $0) }, uniquingKeysWith: { _, last in last })
        }
    }

    /// Unload `names`. They stay registered and searchable.
    public func unload(_ names: Set<String>) {
        guard !names.isEmpty else { return }
        state.withLockedValue { state in
            state.loaded.removeAll { names.contains($0.name) }
            for name in names { state.restored.removeValue(forKey: name) }
        }
    }

    /// Loaded tools `messages` never calls, except those loaded since the
    /// last user message (the model may be about to call them). Compaction
    /// unloads these over the messages since the previous compaction.
    public func unusedLoadedTools(in messages: [Message]) -> Set<String> {
        var used: Set<String> = []
        for message in messages {
            guard case .assistant(let assistant) = message else { continue }
            for block in assistant.content {
                if case .toolCall(let call) = block { used.insert(call.name) }
            }
        }
        if let lastUser = messages.lastIndex(where: { $0.role == .user }) {
            for message in messages[lastUser...] {
                if case .system(let declaration) = message {
                    used.formUnion(declaration.toolsAdded?.map(\.name) ?? [])
                }
            }
        }
        return state.withLockedValue { Set($0.loaded.map(\.name)).subtracting(used) }
    }

    /// Unload `unusedLoadedTools(in:)`. Returns the names unloaded.
    @discardableResult
    public func retainLoaded(usedIn messages: [Message]) -> Set<String> {
        let unused = unusedLoadedTools(in: messages)
        unload(unused)
        return unused
    }

    /// The loaded tools, in load order. A loaded tool that is not registered
    /// (yet) keeps its restored definition and waits for it when called.
    public var tools: [AgentTool] {
        let shared = registryState
        let byName = Dictionary(shared.tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return state.withLockedValue { state in
            state.pruneRemoved(removedAt: shared.removedAt)
            return state.loaded.compactMap { entry in
                byName[entry.name] ?? state.restored[entry.name].map(restoredTool)
            }
        }
    }

    /// Rank the registered tools and load the unloaded matches.
    /// Ranks across all registered tools (loaded and unloaded) so already-loaded
    /// strong matches still anchor IDF and the relative-score threshold, preventing
    /// repeat searches from sliding down into unrelated low-score tail tools.
    public func search(query: String, limit: Int, cancellation: CancellationHandle? = nil) async -> [AgentTool] {
        guard limit > 0 else { return [] }
        await registry.prepare(cancellation)
        if cancellation?.isCancelled == true { return [] }
        let shared = registryState
        return state.withLockedValue { state in
            state.pruneRemoved(removedAt: shared.removedAt)
            let loadedNames = Set(state.loaded.map(\.name))
            var seenNames = Set<String>()
            let uniqueTools = shared.tools.filter { seenNames.insert($0.name).inserted }
            let byName = Dictionary(uniqueTools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            let ranked = ToolSearchRanker()
                .rank(
                    query: query,
                    documents: uniqueTools.map(ToolSearchDocument.init(tool:)),
                    limit: uniqueTools.count
                )
                .filter { !loadedNames.contains($0.name) }
                .prefix(limit)
                .compactMap { byName[$0.name] }
            let matches: [AgentTool]
            if !ranked.isEmpty {
                matches = ranked
            } else {
                // Case-insensitive substring fallback for non-ASCII (e.g. CJK serverLabel) queries.
                let lowered = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                matches = lowered.isEmpty ? [] : Array(
                    uniqueTools.filter { tool in
                        !loadedNames.contains(tool.name)
                            && (tool.name.lowercased().contains(lowered)
                                || tool.description.lowercased().contains(lowered))
                    }.prefix(limit)
                )
            }
            state.loaded.append(contentsOf: matches.map { Loaded(name: $0.name, epoch: shared.epoch) })
            return matches
        }
    }

    /// The loaded tools that `query` matches, best first: ranked among all
    /// registered tools, as `search` would rank them were they not loaded.
    /// Loads nothing.
    public func loadedMatches(query: String, limit: Int) -> [String] {
        let shared = registryState
        return state.withLockedValue { state in
            state.pruneRemoved(removedAt: shared.removedAt)
            let loadedNames = Set(state.loaded.map(\.name))
            guard !loadedNames.isEmpty else { return [] }
            return ToolSearchRanker()
                .rank(query: query, documents: shared.tools.map(ToolSearchDocument.init(tool:)), limit: shared.tools.count)
                .map(\.name)
                .filter { loadedNames.contains($0) }
                .prefix(limit)
                .map { $0 }
        }
    }

    /// Sources that cannot provide tools right now.
    public func unavailableSources() async -> [ToolSourceStatus] {
        await registry.unavailable()
    }

    /// Search registered tools visible to this catalog without mutating the
    /// loaded set (used in static-proxy mode).
    public func searchWithoutLoading(
        query: String,
        limit: Int,
        cancellation: CancellationHandle? = nil
    ) async -> [AgentTool] {
        guard limit > 0 else { return [] }
        await registry.prepare(cancellation)
        if cancellation?.isCancelled == true { return [] }
        let tools = registeredTools
        var seenNames = Set<String>()
        let uniqueTools = tools.filter { seenNames.insert($0.name).inserted }
        let byName = Dictionary(uniqueTools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let ranked = ToolSearchRanker()
            .rank(
                query: query,
                documents: uniqueTools.map(ToolSearchDocument.init(tool:)),
                limit: limit
            )
            .compactMap { byName[$0.name] }
        if !ranked.isEmpty {
            return ranked
        }
        let lowered = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return [] }
        return Array(
            uniqueTools.filter { tool in
                tool.name.lowercased().contains(lowered)
                    || tool.description.lowercased().contains(lowered)
            }.prefix(limit)
        )
    }

    /// Look up a visible registered tool by exact name, awaiting `prepare` only
    /// when the tool is not registered yet (so already-registered static tools
    /// execute immediately while connecting MCP servers still finish first).
    public func resolveTool(
        named name: String,
        cancellation: CancellationHandle? = nil
    ) async -> AgentTool? {
        guard permits(name) else { return nil }
        if let existing = registeredTools.first(where: { $0.name == name }) {
            return existing
        }
        await registry.prepare(cancellation)
        if cancellation?.isCancelled == true { return nil }
        return registeredTools.first(where: { $0.name == name })
    }

    private func restoredTool(_ definition: Tool) -> AgentTool {
        let registry = registry
        return AgentTool(
            name: definition.name,
            label: definition.name,
            description: definition.description,
            parameters: definition.parameters
        ) { toolCallId, args, cancellation, onUpdate in
            await registry.prepare(cancellation)
            guard let tool = registry.state.withLockedValue({ state in state.tools.first { $0.name == definition.name } }) else {
                throw CodingToolError.runtime("\(definition.name) is not available: its server did not provide it")
            }
            return try await tool.execute(toolCallId, args, cancellation, onUpdate)
        }
    }
}

// MARK: - Tool

/// The fixed line naming sources that cannot provide tools right now.
func unavailableNote(_ sources: [ToolSourceStatus]) -> String? {
    guard !sources.isEmpty else { return nil }
    return "Not connected: " + sources.map { "\($0.name) (\($0.reason))" }.joined(separator: ", ")
}

public let toolSearchToolName = "tool_search"
public let callDeferredToolName = "call_tool"
public let defaultToolSearchLimit = 5

/// Description kept static so it never changes as tools are registered,
/// which would invalidate the prompt cache.
let toolSearchDescription = """
Searches deferred tool metadata with BM25 and loads the matching tools for your next call.

Some tools, such as the tools of MCP servers, are not provided to you upfront. Use this tool \
(`\(toolSearchToolName)`) to find and load the tools you need. For MCP tool discovery, always use \
`\(toolSearchToolName)`.
"""

/// Static-proxy `tool_search` description: keeps top-level `tools` fixed so
/// prompt caches and tool-keyed relay sessions never invalidate.
let staticProxyToolSearchDescription = """
Searches deferred tool metadata with BM25 and returns matching tool names, descriptions, and parameter schemas.

Some tools, such as lower-frequency built-in tools and MCP server tools, are not provided to you upfront. \
Use `\(toolSearchToolName)` to discover them, then invoke any discovered tool via `\(callDeferredToolName)` \
with its exact `name` and `arguments`. For MCP tool discovery, always use `\(toolSearchToolName)`.
"""

/// Static-proxy `call_tool` description.
let callDeferredToolDescription = """
Executes a deferred tool discovered via `\(toolSearchToolName)` by exact name and JSON arguments.

Use `\(toolSearchToolName)` first to inspect a deferred tool's exact name and parameter schema, then call it \
here with `name` and `arguments`.
"""

/// The `tool_search` tool for a catalog.
public func makeToolSearchTool(catalog: ToolCatalog) -> AgentTool {
    var tool = AgentTool(
        name: toolSearchToolName,
        label: "Tool search",
        description: toolSearchDescription,
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "query": .object([
                    "type": .string("string"),
                    "description": .string("Search query for deferred tools."),
                ]),
                "limit": .object([
                    "type": .string("integer"),
                    "minimum": .int(1),
                    "description": .string("Maximum number of tools to load. Defaults to \(defaultToolSearchLimit)."),
                ]),
            ]),
            "required": .array([.string("query")]),
        ]),
        execute: { _, args, cancellation, _ in
            guard case .object(let object) = args,
                  case .string(let query)? = object["query"],
                  !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CodingToolError.invalidArgument("tool_search: query must not be empty")
            }
            var limit = defaultToolSearchLimit
            if case .int(let value)? = object["limit"] {
                guard value > 0 else { throw CodingToolError.invalidArgument("tool_search: limit must be positive") }
                limit = value
            }
            let tools = await catalog.search(query: query, limit: limit, cancellation: cancellation)
            try cancellation?.throwIfCancelled()
            let note = tools.count < limit ? unavailableNote(await catalog.unavailableSources()) : nil
            guard !tools.isEmpty else {
                // A search for tools that are already loaded finds nothing to
                // load; saying so keeps the model from deciding they are gone.
                let loaded = catalog.loadedMatches(query: query, limit: limit)
                if !loaded.isEmpty {
                    return AgentToolResult(
                        content: [.text(TextContent(
                            text: "Already loaded (call directly): " + loaded.joined(separator: ", ")
                                + (note.map { "\n\n" + $0 } ?? "")
                        ))],
                        details: .object([
                            "loaded": .array([]),
                            "alreadyLoaded": .array(loaded.map { .string($0) }),
                        ]),
                        uiDisplay: ["already loaded \(loaded.joined(separator: ", "))"]
                    )
                }
                return AgentToolResult(
                    content: [.text(TextContent(text: "No matching tools found." + (note.map { "\n\n" + $0 } ?? "")))],
                    details: .object(["loaded": .array([])]),
                    uiDisplay: ["no matching tools"]
                )
            }
            let lines = tools.map { tool -> String in
                let summary = tool.description.split(whereSeparator: \.isNewline).first
                    .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
                return "- \(tool.name): \(summary)"
            }
            var text = "Loaded \(tools.count) tool\(tools.count == 1 ? "" : "s"). They are available from your next call:\n"
                + lines.joined(separator: "\n")
            if let note { text += "\n\n" + note }
            return AgentToolResult(
                content: [.text(TextContent(text: text))],
                details: .object(["loaded": .array(tools.map { .string($0.name) })]),
                uiDisplay: ["loaded \(tools.map(\.name).joined(separator: ", "))"]
            )
        }
    )
    tool.omitsBlankOptionalArguments = true
    return tool
}

private func compactJSONSchemaString(_ schema: JSONValue) -> String {
    let normalized: JSONValue
    if case .object(let dict) = schema, !dict.isEmpty {
        normalized = .object(dict)
    } else {
        normalized = .object(["type": .string("object")])
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
    guard let data = try? encoder.encode(normalized),
          let text = String(data: data, encoding: .utf8) else {
        return #"{"type":"object"}"#
    }
    return text
}

/// Static-proxy `tool_search`: returns matching deferred tool descriptions and
/// compact JSON parameter schemas without mutating the top-level `tools` list.
public func makeStaticProxyToolSearchTool(catalog: ToolCatalog) -> AgentTool {
    var tool = AgentTool(
        name: toolSearchToolName,
        label: "Tool search",
        description: staticProxyToolSearchDescription,
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "query": .object([
                    "type": .string("string"),
                    "description": .string("Search query for deferred tools."),
                ]),
                "limit": .object([
                    "type": .string("integer"),
                    "minimum": .int(1),
                    "description": .string("Maximum number of matching tools to return. Defaults to \(defaultToolSearchLimit)."),
                ]),
            ]),
            "required": .array([.string("query")]),
        ]),
        execute: { _, args, cancellation, _ in
            guard case .object(let object) = args,
                  case .string(let query)? = object["query"],
                  !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CodingToolError.invalidArgument("tool_search: query must not be empty")
            }
            var limit = defaultToolSearchLimit
            if case .int(let value)? = object["limit"] {
                guard value > 0 else { throw CodingToolError.invalidArgument("tool_search: limit must be positive") }
                limit = value
            }
            let matches = await catalog.searchWithoutLoading(query: query, limit: limit, cancellation: cancellation)
            try cancellation?.throwIfCancelled()
            let note = matches.count < limit ? unavailableNote(await catalog.unavailableSources()) : nil
            guard !matches.isEmpty else {
                return AgentToolResult(
                    content: [.text(TextContent(text: "No matching tools found." + (note.map { "\n\n" + $0 } ?? "")))],
                    details: .object(["matches": .array([]), "loaded": .array([])]),
                    uiDisplay: ["no matching tools"]
                )
            }
            let sections = matches.map { match -> String in
                let desc = match.description.trimmingCharacters(in: .whitespacesAndNewlines)
                let schema = compactJSONSchemaString(match.parameters)
                if desc.isEmpty {
                    return "### \(match.name)\nParameters: \(schema)"
                }
                return "### \(match.name)\n\(desc)\nParameters: \(schema)"
            }
            var text = "Found \(matches.count) tool\(matches.count == 1 ? "" : "s"). Invoke via `\(callDeferredToolName)` with `{\"name\": \"<tool_name>\", \"arguments\": {...}}`:\n\n"
                + sections.joined(separator: "\n\n")
            if let note { text += "\n\n" + note }
            return AgentToolResult(
                content: [.text(TextContent(text: text))],
                details: .object([
                    "matches": .array(matches.map { .string($0.name) }),
                    "loaded": .array([]),
                ]),
                uiDisplay: ["found \(matches.map(\.name).joined(separator: ", "))"]
            )
        }
    )
    tool.omitsBlankOptionalArguments = true
    return tool
}

/// Static-proxy `call_tool`: validates arguments against the target deferred
/// tool's JSON Schema and executes it directly without changing `tools`.
public func makeCallDeferredTool(catalog: ToolCatalog) -> AgentTool {
    var tool = AgentTool(
        name: callDeferredToolName,
        label: "Call tool",
        description: callDeferredToolDescription,
        parameters: .object([
            "type": .string("object"),
            "properties": .object([
                "name": .object([
                    "type": .string("string"),
                    "description": .string("Exact name of the deferred tool to invoke."),
                ]),
                "arguments": .object([
                    "type": .string("object"),
                    "description": .string("JSON arguments object matching the target tool's parameter schema. Defaults to {}."),
                ]),
            ]),
            "required": .array([.string("name")]),
        ]),
        execute: { toolCallId, args, cancellation, onUpdate in
            guard case .object(let object) = args,
                  case .string(let rawName)? = object["name"] else {
                throw CodingToolError.invalidArgument("\(callDeferredToolName): name must be a non-empty string")
            }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                throw CodingToolError.invalidArgument("\(callDeferredToolName): name must not be empty")
            }
            let rawArguments: JSONValue
            switch object["arguments"] {
            case nil, .null:
                rawArguments = .object([:])
            case .object(let dict):
                rawArguments = .object(dict)
            case .string(let jsonString):
                let trimmed = jsonString.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    rawArguments = .object([:])
                } else if let data = trimmed.data(using: .utf8),
                          let decoded = try? JSONDecoder().decode(JSONValue.self, from: data),
                          case .object = decoded {
                    rawArguments = decoded
                } else {
                    throw CodingToolError.invalidArgument("\(callDeferredToolName): arguments must be a JSON object")
                }
            default:
                throw CodingToolError.invalidArgument("\(callDeferredToolName): arguments must be a JSON object")
            }

            guard let target = await catalog.resolveTool(named: name, cancellation: cancellation) else {
                try cancellation?.throwIfCancelled()
                let directNames = catalog.directToolNames().filter {
                    $0 != callDeferredToolName && $0 != toolSearchToolName
                }
                if directNames.contains(name) {
                    throw CodingToolError.invalidArgument(
                        "\(callDeferredToolName): '\(name)' is a direct tool, not a deferred tool. Call '\(name)' directly instead of wrapping it in `\(callDeferredToolName)`."
                    )
                }
                let deferredNames = catalog.registeredTools.map(\.name)
                let deferredSuggestions = JSONSchema.closestToolNames(for: name, in: deferredNames, limit: 3)
                let directSuggestions = JSONSchema.closestToolNames(for: name, in: directNames, limit: 2)
                var hintParts: [String] = []
                if !deferredSuggestions.isEmpty {
                    hintParts.append("Did you mean deferred tool: \(deferredSuggestions.joined(separator: ", "))?")
                }
                if !directSuggestions.isEmpty {
                    hintParts.append("Or direct tool (call directly): \(directSuggestions.joined(separator: ", "))?")
                }
                if hintParts.isEmpty {
                    hintParts.append("If it is already in your tool list, call it directly; otherwise use `\(toolSearchToolName)` to find available deferred tools.")
                }
                let note = unavailableNote(await catalog.unavailableSources())
                let suffix = note.map { "\n\n" + $0 } ?? ""
                throw CodingToolError.invalidArgument(
                    "\(callDeferredToolName): unknown deferred tool '\(name)'. \(hintParts.joined(separator: " "))\(suffix)"
                )
            }
            try cancellation?.throwIfCancelled()

            let normalizedArgs = target.normalizingBlankOptionalArguments(rawArguments)
            let validationErrors = JSONSchema.validateAll(normalizedArgs, against: target.parameters)
            if !validationErrors.isEmpty {
                throw CodingToolError.invalidArgument(
                    "\(target.name): \(JSONSchema.formatValidationErrors(validationErrors, schema: target.parameters))"
                )
            }
            let validatedArgs = normalizedArgs

            var result = try await target.execute(toolCallId, validatedArgs, cancellation, onUpdate)
            if result.uiDisplay == nil || result.uiDisplay?.isEmpty == true {
                result.uiDisplay = [target.name]
            }
            return result
        }
    )
    tool.omitsBlankOptionalArguments = true
    return tool
}
