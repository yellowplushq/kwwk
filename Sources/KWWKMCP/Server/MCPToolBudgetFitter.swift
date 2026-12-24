import Foundation
import KWWKAgent
import KWWKAI

/// Budget configuration for fitting host MCP tool declarations into constrained
/// external CLI declaration pools (such as CLIs that wrap each MCP tool with
/// per-tool metadata and share a combined declaration budget with skills).
public struct MCPToolBudgetConfig: Sendable, Hashable {
    /// Maximum raw UTF-8 byte count across all directly exposed tool declarations.
    public var rawLimit: Int
    /// Maximum wrapped UTF-8 byte count across all directly exposed tools
    /// (raw bytes plus `perToolWrapperOverhead` per tool).
    public var wrappedLimit: Int
    /// Estimated per-tool wrapper overhead added by external CLI runtimes
    /// (~46 B description + ~275 B `toolSummary` + framing ≈ 350 B).
    public var perToolWrapperOverhead: Int
    /// Maximum UTF-8 byte length for a compacted tool description.
    public var maxDescriptionBytes: Int
    /// Maximum UTF-8 byte length for a compacted schema property description.
    public var maxPropertyDescriptionBytes: Int
    /// Name of the auto-injected meta-tool that executes any hidden/overflow tool.
    public var hostToolName: String
    /// Name of the auto-injected meta-tool that searches hidden/overflow tools.
    public var toolSearchName: String
    /// When `true`, always expose `hostToolName` and `toolSearchName` in
    /// `tools/list` even when all current tools fit directly (so dynamic MCP
    /// tools added mid-session remain discoverable and callable without
    /// changing `tools/list`).
    public var alwaysExposeMetaTools: Bool

    public init(
        rawLimit: Int = 22_000,
        wrappedLimit: Int = 31_000,
        perToolWrapperOverhead: Int = 350,
        maxDescriptionBytes: Int = 384,
        maxPropertyDescriptionBytes: Int = 140,
        hostToolName: String = "host_tool",
        toolSearchName: String = "tool_search",
        alwaysExposeMetaTools: Bool = false
    ) {
        self.rawLimit = max(0, rawLimit)
        self.wrappedLimit = max(0, wrappedLimit)
        self.perToolWrapperOverhead = max(0, perToolWrapperOverhead)
        self.maxDescriptionBytes = max(32, maxDescriptionBytes)
        self.maxPropertyDescriptionBytes = max(24, maxPropertyDescriptionBytes)
        self.hostToolName = hostToolName
        self.toolSearchName = toolSearchName
        self.alwaysExposeMetaTools = alwaysExposeMetaTools
    }
}

/// Candidate tool considered by `MCPToolBudgetFitter`.
public struct MCPToolBudgetCandidate: Sendable, Hashable {
    public var tool: MCPTool
    /// Higher values are prioritized for direct exposure in `tools/list`.
    public var priority: Int
    /// Strongly prefers direct exposure ahead of non-pinned candidates.
    public var pinDirect: Bool
    /// When `true`, always place this tool into `overflowTools` behind
    /// `tool_search` + `host_tool` instead of exposing it directly in
    /// `tools/list` (keeping `tools/list` stable across dynamic MCP reconnects).
    public var deferToProxy: Bool

    public init(tool: MCPTool, priority: Int = 0, pinDirect: Bool = false, deferToProxy: Bool = false) {
        self.tool = tool
        self.priority = priority
        self.pinDirect = pinDirect
        self.deferToProxy = deferToProxy
    }
}

/// Output of fitting a candidate tool set within `MCPToolBudgetConfig`.
public struct MCPToolBudgetFitResult: Sendable, Hashable {
    /// Tools advertised directly in `tools/list` (including `host_tool` and
    /// `tool_search` whenever any candidate overflowed).
    public var exposedTools: [MCPTool]
    /// Tools omitted from `tools/list` due to budget limits, still discoverable
    /// via `tool_search` and callable via `host_tool`.
    public var overflowTools: [MCPTool]
    /// Total raw UTF-8 bytes of `exposedTools`.
    public var totalRawBytes: Int
    /// Total wrapped UTF-8 bytes of `exposedTools`.
    public var totalWrappedBytes: Int
    /// True when overflow occurred and meta-tools were injected.
    public var usedOverflowMetaTools: Bool

    public init(
        exposedTools: [MCPTool],
        overflowTools: [MCPTool],
        totalRawBytes: Int,
        totalWrappedBytes: Int,
        usedOverflowMetaTools: Bool
    ) {
        self.exposedTools = exposedTools
        self.overflowTools = overflowTools
        self.totalRawBytes = totalRawBytes
        self.totalWrappedBytes = totalWrappedBytes
        self.usedOverflowMetaTools = usedOverflowMetaTools
    }
}

/// Fits MCP tool descriptors into a dual raw + wrapped UTF-8 byte budget.
///
/// When all tools fit directly, they are returned untouched (or compacted if
/// compaction is enough to avoid overflow). When tools exceed either limit,
/// high-priority tools are exposed directly while overflow tools remain
/// discoverable and executable through auto-injected `tool_search` and
/// `host_tool` meta-tools.
public struct MCPToolBudgetFitter: Sendable {
    public var config: MCPToolBudgetConfig

    public init(config: MCPToolBudgetConfig = MCPToolBudgetConfig()) {
        self.config = config
    }

    /// Fit candidate tools into the configured raw and wrapped byte budgets.
    public func fit(_ rawCandidates: [MCPToolBudgetCandidate]) -> MCPToolBudgetFitResult {
        let candidates = Self.deduplicate(rawCandidates)
        let forceMetaTools = config.alwaysExposeMetaTools || candidates.contains { $0.deferToProxy }

        guard !candidates.isEmpty else {
            guard forceMetaTools else {
                return MCPToolBudgetFitResult(
                    exposedTools: [],
                    overflowTools: [],
                    totalRawBytes: 0,
                    totalWrappedBytes: 0,
                    usedOverflowMetaTools: false
                )
            }
            let standardMeta = makeMetaTools(ultraCompact: false, excluding: [])
            let standardRaw = standardMeta.reduce(0) { $0 + encodedByteCount(of: $1) }
            let standardWrapped = standardRaw + standardMeta.count * config.perToolWrapperOverhead
            let meta = (standardRaw <= config.rawLimit && standardWrapped <= config.wrappedLimit)
                ? standardMeta
                : makeMetaTools(ultraCompact: true, excluding: [])
            let raw = meta.reduce(0) { $0 + encodedByteCount(of: $1) }
            let wrapped = raw + meta.count * config.perToolWrapperOverhead
            return MCPToolBudgetFitResult(
                exposedTools: meta,
                overflowTools: [],
                totalRawBytes: raw,
                totalWrappedBytes: wrapped,
                usedOverflowMetaTools: !meta.isEmpty
            )
        }

        // Fast path 1: all tools fit verbatim without compaction or meta-tools.
        if !forceMetaTools {
            let rawVerbatim = candidates.reduce(0) { $0 + encodedByteCount(of: $1.tool) }
            let wrappedVerbatim = rawVerbatim + candidates.count * config.perToolWrapperOverhead
            if rawVerbatim <= config.rawLimit && wrappedVerbatim <= config.wrappedLimit {
                return MCPToolBudgetFitResult(
                    exposedTools: candidates.map(\.tool),
                    overflowTools: [],
                    totalRawBytes: rawVerbatim,
                    totalWrappedBytes: wrappedVerbatim,
                    usedOverflowMetaTools: false
                )
            }

            let hasPinned = candidates.contains { $0.pinDirect }
            let hasUnpinned = candidates.contains { !$0.pinDirect }

            // Fast path 2a/2b: when both pinned and unpinned tools are present,
            // compact ONLY non-pinned tools first so `pinDirect` tools keep their
            // full tool and property descriptions intact.
            if hasPinned && hasUnpinned {
                for aggressiveUnpinned in [false, true] {
                    let mixed = candidates.map { candidate in
                        candidate.pinDirect
                            ? stripAuxiliaryMetadata(candidate.tool)
                            : compactTool(candidate.tool, aggressive: aggressiveUnpinned)
                    }
                    let rawMixed = mixed.reduce(0) { $0 + encodedByteCount(of: $1) }
                    let wrappedMixed = rawMixed + mixed.count * config.perToolWrapperOverhead
                    if rawMixed <= config.rawLimit && wrappedMixed <= config.wrappedLimit {
                        return MCPToolBudgetFitResult(
                            exposedTools: mixed,
                            overflowTools: [],
                            totalRawBytes: rawMixed,
                            totalWrappedBytes: wrappedMixed,
                            usedOverflowMetaTools: false
                        )
                    }
                }
            }
        }

        // Precompute overflow meta-tool cost so we know whether `pinDirect`
        // tools fit with full descriptions by overflowing non-pinned tools.
        let existingNames = Set(candidates.map(\.tool.name))
        let standardMeta = makeMetaTools(ultraCompact: false, excluding: existingNames)
        let standardMetaRaw = standardMeta.reduce(0) { $0 + encodedByteCount(of: $1) }
        let standardMetaWrapped = standardMetaRaw + standardMeta.count * config.perToolWrapperOverhead

        let metaTools: [MCPTool]
        let metaRaw: Int
        let metaWrapped: Int
        if standardMetaRaw <= config.rawLimit && standardMetaWrapped <= config.wrappedLimit {
            metaTools = standardMeta
            metaRaw = standardMetaRaw
            metaWrapped = standardMetaWrapped
        } else {
            let ultraMeta = makeMetaTools(ultraCompact: true, excluding: existingNames)
            metaTools = ultraMeta
            metaRaw = ultraMeta.reduce(0) { $0 + encodedByteCount(of: $1) }
            metaWrapped = metaRaw + ultraMeta.count * config.perToolWrapperOverhead
        }

        // Partition proxy-deferred tools out first so they stay behind
        // `tool_search` + `host_tool` without shifting `tools/list`.
        let indexedAll = candidates.enumerated().map { (offset: $0.offset, element: $0.element) }
        let deferred = indexedAll.filter { $0.element.deferToProxy }
        let directEligible = indexedAll.filter { !$0.element.deferToProxy }

        // Fast path when meta-tools are forced and all direct-eligible tools fit verbatim alongside them.
        if forceMetaTools {
            let directRaw = directEligible.reduce(0) { $0 + encodedByteCount(of: $1.element.tool) }
            let directWrapped = directRaw + directEligible.count * config.perToolWrapperOverhead
            if metaRaw + directRaw <= config.rawLimit && metaWrapped + directWrapped <= config.wrappedLimit {
                var exposed = directEligible.map(\.element.tool)
                exposed.append(contentsOf: metaTools)
                let overflow = deferred.map { stripAuxiliaryMetadata($0.element.tool) }
                let finalRaw = exposed.reduce(0) { $0 + encodedByteCount(of: $1) }
                let finalWrapped = finalRaw + exposed.count * config.perToolWrapperOverhead
                return MCPToolBudgetFitResult(
                    exposedTools: exposed,
                    overflowTools: overflow,
                    totalRawBytes: finalRaw,
                    totalWrappedBytes: finalWrapped,
                    usedOverflowMetaTools: !metaTools.isEmpty
                )
            }
        }

        let pinned = directEligible
            .filter { $0.element.pinDirect }
            .sorted { lhs, rhs in
                if lhs.element.priority != rhs.element.priority {
                    return lhs.element.priority > rhs.element.priority
                }
                return lhs.offset < rhs.offset
            }
        let unpinned = directEligible
            .filter { !$0.element.pinDirect }
            .sorted { lhs, rhs in
                if lhs.element.priority != rhs.element.priority {
                    return lhs.element.priority > rhs.element.priority
                }
                return lhs.offset < rhs.offset
            }

        let pinnedFull = pinned.map { (offset: $0.offset, tool: stripAuxiliaryMetadata($0.element.tool)) }
        let pinnedFullRaw = pinnedFull.reduce(0) { $0 + encodedByteCount(of: $1.tool) }
        let pinnedFullWrapped = pinnedFullRaw + pinnedFull.count * config.perToolWrapperOverhead
        let canPreserveAllPinnedDescriptions = !pinned.isEmpty
            && !unpinned.isEmpty
            && (metaRaw + pinnedFullRaw <= config.rawLimit)
            && (metaWrapped + pinnedFullWrapped <= config.wrappedLimit)

        // When there are no pinned tools (or pinned tools alone cannot fit
        // untruncated even if unpinned tools overflow), try compacting all
        // tools directly to avoid overflow meta-tools.
        if !forceMetaTools, !canPreserveAllPinnedDescriptions {
            // Fast path 2: standard compaction lets every tool fit directly without overflow.
            let compactedAll = candidates.map { compactTool($0.tool, aggressive: false) }
            let rawCompacted = compactedAll.reduce(0) { $0 + encodedByteCount(of: $1) }
            let wrappedCompacted = rawCompacted + compactedAll.count * config.perToolWrapperOverhead
            if rawCompacted <= config.rawLimit && wrappedCompacted <= config.wrappedLimit {
                return MCPToolBudgetFitResult(
                    exposedTools: compactedAll,
                    overflowTools: [],
                    totalRawBytes: rawCompacted,
                    totalWrappedBytes: wrappedCompacted,
                    usedOverflowMetaTools: false
                )
            }

            // Fast path 3: aggressive compaction fits all tools directly without overflow.
            let aggressiveAll = candidates.map { compactTool($0.tool, aggressive: true) }
            let rawAggressive = aggressiveAll.reduce(0) { $0 + encodedByteCount(of: $1) }
            let wrappedAggressive = rawAggressive + aggressiveAll.count * config.perToolWrapperOverhead
            if rawAggressive <= config.rawLimit && wrappedAggressive <= config.wrappedLimit {
                return MCPToolBudgetFitResult(
                    exposedTools: aggressiveAll,
                    overflowTools: [],
                    totalRawBytes: rawAggressive,
                    totalWrappedBytes: wrappedAggressive,
                    usedOverflowMetaTools: false
                )
            }
        }

        var selectedWithOrder: [(index: Int, tool: MCPTool)] = []
        var overflowWithOrder: [(index: Int, tool: MCPTool)] = deferred.map {
            ($0.offset, stripAuxiliaryMetadata($0.element.tool))
        }
        var usedRaw = metaRaw
        var usedWrapped = metaWrapped

        // Fit `pinDirect` tools first:
        // 1. Preserve full tool & property descriptions when all pinned tools fit.
        // 2. Fall back to normal compaction only when full pinned descriptions exceed budget.
        // 3. Fall back to aggressive compaction before overflowing any `pinDirect` tool
        //    so earlier verbose pinned tools never crowd out later ones.
        if !pinned.isEmpty {
            if usedRaw + pinnedFullRaw <= config.rawLimit && usedWrapped + pinnedFullWrapped <= config.wrappedLimit {
                for item in pinnedFull {
                    selectedWithOrder.append((item.offset, item.tool))
                }
                usedRaw += pinnedFullRaw
                usedWrapped += pinnedFullWrapped
            } else {
                let pinnedNormals = pinned.map { (offset: $0.offset, tool: compactTool($0.element.tool, aggressive: false)) }
                let pinnedNormalRaw = pinnedNormals.reduce(0) { $0 + encodedByteCount(of: $1.tool) }
                let pinnedNormalWrapped = pinnedNormalRaw + pinnedNormals.count * config.perToolWrapperOverhead

                if usedRaw + pinnedNormalRaw <= config.rawLimit && usedWrapped + pinnedNormalWrapped <= config.wrappedLimit {
                    for item in pinnedNormals {
                        selectedWithOrder.append((item.offset, item.tool))
                    }
                    usedRaw += pinnedNormalRaw
                    usedWrapped += pinnedNormalWrapped
                } else {
                    for entry in pinned {
                        let aggressive = compactTool(entry.element.tool, aggressive: true)
                        let aggRaw = encodedByteCount(of: aggressive)
                        let aggWrapped = aggRaw + config.perToolWrapperOverhead
                        if usedRaw + aggRaw <= config.rawLimit && usedWrapped + aggWrapped <= config.wrappedLimit {
                            selectedWithOrder.append((entry.offset, aggressive))
                            usedRaw += aggRaw
                            usedWrapped += aggWrapped
                        } else {
                            overflowWithOrder.append((entry.offset, compactTool(entry.element.tool, aggressive: false)))
                        }
                    }
                }
            }
        }

        for entry in unpinned {
            let normal = compactTool(entry.element.tool, aggressive: false)
            let normalRaw = encodedByteCount(of: normal)
            let normalWrapped = normalRaw + config.perToolWrapperOverhead

            if usedRaw + normalRaw <= config.rawLimit && usedWrapped + normalWrapped <= config.wrappedLimit {
                selectedWithOrder.append((entry.offset, normal))
                usedRaw += normalRaw
                usedWrapped += normalWrapped
                continue
            }

            let aggressive = compactTool(entry.element.tool, aggressive: true)
            let aggRaw = encodedByteCount(of: aggressive)
            let aggWrapped = aggRaw + config.perToolWrapperOverhead

            if usedRaw + aggRaw <= config.rawLimit && usedWrapped + aggWrapped <= config.wrappedLimit {
                selectedWithOrder.append((entry.offset, aggressive))
                usedRaw += aggRaw
                usedWrapped += aggWrapped
                continue
            }

            overflowWithOrder.append((entry.offset, normal))
        }

        // Preserve stable declaration order for exposed and overflow lists.
        var exposed = selectedWithOrder.sorted { $0.index < $1.index }.map(\.tool)
        let overflow = overflowWithOrder.sorted { $0.index < $1.index }.map(\.tool)

        let includeMetaTools = forceMetaTools || !overflow.isEmpty
        if includeMetaTools {
            exposed.append(contentsOf: metaTools)
        }

        let finalRaw = exposed.reduce(0) { $0 + encodedByteCount(of: $1) }
        let finalWrapped = finalRaw + exposed.count * config.perToolWrapperOverhead
        return MCPToolBudgetFitResult(
            exposedTools: exposed,
            overflowTools: overflow,
            totalRawBytes: finalRaw,
            totalWrappedBytes: finalWrapped,
            usedOverflowMetaTools: includeMetaTools && !metaTools.isEmpty
        )
    }

    /// Drop non-essential display metadata (`title`, `outputSchema`, `annotations`)
    /// while preserving the tool's full description and full input schema
    /// (including every property description) untruncated.
    private func stripAuxiliaryMetadata(_ tool: MCPTool) -> MCPTool {
        var copy = tool
        copy.title = nil
        copy.outputSchema = nil
        copy.annotations = nil
        return copy
    }

    /// Compact a tool descriptor while preserving valid JSON Schema structure.
    public func compactTool(_ tool: MCPTool, aggressive: Bool) -> MCPTool {
        var copy = tool
        copy.title = nil
        copy.outputSchema = nil
        copy.annotations = nil

        if let description = tool.description {
            let trimmed = Self.collapseWhitespace(description)
            let cap = aggressive ? min(120, config.maxDescriptionBytes) : config.maxDescriptionBytes
            copy.description = Self.truncateUTF8(trimmed, maxBytes: cap)
        }

        copy.inputSchema = compactSchema(
            tool.inputSchema,
            dropDescriptions: aggressive,
            maxDescriptionBytes: aggressive ? 0 : config.maxPropertyDescriptionBytes,
            isRoot: true
        )
        return copy
    }

    /// Compact a JSON Schema value by dropping non-essential metadata and
    /// trimming verbose descriptions while retaining structural validation keys
    /// (including `$ref`, `$defs`, `definitions`, `additionalProperties`, and
    /// empty `{}` property schemas).
    public func compactSchema(
        _ schema: JSONValue,
        dropDescriptions: Bool = false,
        maxDescriptionBytes: Int = 140,
        isRoot: Bool = true
    ) -> JSONValue {
        guard case .object(let object) = schema else { return schema }

        var compacted: [String: JSONValue] = [:]
        if let type = object["type"] { compacted["type"] = type }
        if let required = object["required"] { compacted["required"] = required }
        if let enumValues = object["enum"] { compacted["enum"] = enumValues }
        if let constValue = object["const"] { compacted["const"] = constValue }
        if let format = object["format"] { compacted["format"] = format }
        if let ref = object["$ref"] { compacted["$ref"] = ref }
        if let additional = object["additionalProperties"] {
            switch additional {
            case .bool:
                compacted["additionalProperties"] = additional
            case .object:
                compacted["additionalProperties"] = compactSchema(
                    additional,
                    dropDescriptions: dropDescriptions,
                    maxDescriptionBytes: maxDescriptionBytes,
                    isRoot: false
                )
            default:
                compacted["additionalProperties"] = additional
            }
        }
        for defsKey in ["$defs", "definitions"] {
            if case .object(let defs)? = object[defsKey] {
                var nextDefs: [String: JSONValue] = [:]
                for (name, defSchema) in defs {
                    nextDefs[name] = compactSchema(
                        defSchema,
                        dropDescriptions: dropDescriptions,
                        maxDescriptionBytes: maxDescriptionBytes,
                        isRoot: false
                    )
                }
                compacted[defsKey] = .object(nextDefs)
            }
        }
        if !dropDescriptions, case .string(let desc)? = object["description"], maxDescriptionBytes > 0 {
            let clean = Self.collapseWhitespace(desc)
            if !clean.isEmpty {
                compacted["description"] = .string(Self.truncateUTF8(clean, maxBytes: maxDescriptionBytes))
            }
        }
        if case .object(let props)? = object["properties"] {
            var nextProps: [String: JSONValue] = [:]
            for (key, value) in props {
                nextProps[key] = compactSchema(
                    value,
                    dropDescriptions: dropDescriptions,
                    maxDescriptionBytes: maxDescriptionBytes,
                    isRoot: false
                )
            }
            compacted["properties"] = .object(nextProps)
        }
        if let items = object["items"] {
            compacted["items"] = compactSchema(
                items,
                dropDescriptions: dropDescriptions,
                maxDescriptionBytes: maxDescriptionBytes,
                isRoot: false
            )
        }
        for combinator in ["anyOf", "oneOf", "allOf"] {
            if case .array(let variants)? = object[combinator] {
                compacted[combinator] = .array(variants.map {
                    compactSchema(
                        $0,
                        dropDescriptions: dropDescriptions,
                        maxDescriptionBytes: maxDescriptionBytes,
                        isRoot: false
                    )
                })
            }
        }
        if isRoot && compacted.isEmpty {
            compacted["type"] = .string("object")
        }
        return .object(compacted)
    }

    /// UTF-8 byte count of the compact JSON encoding of `tool`.
    public func encodedByteCount(of tool: MCPTool) -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        guard let data = try? encoder.encode(tool.json) else { return 0 }
        return data.count
    }

    /// Wrapped UTF-8 byte count (`encodedByteCount + perToolWrapperOverhead`).
    public func wrappedByteCount(of tool: MCPTool) -> Int {
        encodedByteCount(of: tool) + config.perToolWrapperOverhead
    }

    /// Search overflow tools by query using BM25 ranking with a substring fallback.
    public func searchOverflow(
        query: String,
        in overflowTools: [MCPTool],
        limit: Int = defaultToolSearchLimit
    ) -> [MCPTool] {
        guard !overflowTools.isEmpty, limit > 0 else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return Array(overflowTools.prefix(limit))
        }

        let documents = overflowTools.map { tool in
            var textParts = [
                tool.name,
                tool.name.replacingOccurrences(of: "_", with: " "),
                tool.description ?? "",
            ]
            Self.appendSchemaSearchText(tool.inputSchema, to: &textParts)
            return ToolSearchDocument(
                name: tool.name,
                text: textParts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    .joined(separator: " ")
            )
        }
        let ranker = ToolSearchRanker()
        let matches = ranker.rank(query: trimmed, documents: documents, limit: limit)
        let byName = Dictionary(
            overflowTools.map { ($0.name, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        if !matches.isEmpty {
            return matches.compactMap { byName[$0.name] }
        }

        // Substring fallback for partial names or symbols that BM25 tokenization drops.
        let lowered = trimmed.lowercased()
        return Array(
            overflowTools.filter { tool in
                tool.name.lowercased().contains(lowered)
                    || (tool.description?.lowercased().contains(lowered) ?? false)
            }.prefix(limit)
        )
    }

    /// Build the `host_tool` and `tool_search` meta-tool descriptors.
    public func makeMetaTools(ultraCompact: Bool = false, excluding existingNames: Set<String> = []) -> [MCPTool] {
        var result: [MCPTool] = []
        if !existingNames.contains(config.hostToolName) {
            let hostSchema: JSONValue = .object([
                "type": "object",
                "properties": .object([
                    "name": .object(ultraCompact
                        ? ["type": "string"]
                        : ["type": "string", "description": "Exact tool name to invoke"]),
                    "arguments": .object(ultraCompact
                        ? ["type": "object"]
                        : ["type": "object", "description": "JSON arguments object for the target tool"]),
                ]),
                "required": .array([.string("name")]),
            ])
            result.append(MCPTool(
                name: config.hostToolName,
                description: ultraCompact
                    ? "Call hidden tool by name."
                    : "Execute any hidden or overflow host tool by exact name and JSON arguments.",
                inputSchema: hostSchema
            ))
        }
        if !existingNames.contains(config.toolSearchName) {
            let searchSchema: JSONValue = .object([
                "type": "object",
                "properties": .object([
                    "query": .object(ultraCompact
                        ? ["type": "string"]
                        : ["type": "string", "description": "Search keywords (empty lists tools)"]),
                    "limit": .object(ultraCompact
                        ? ["type": "integer"]
                        : ["type": "integer", "description": .string("Max tools to return (default \(defaultToolSearchLimit))")]),
                ]),
                "required": .array([.string("query")]),
            ])
            result.append(MCPTool(
                name: config.toolSearchName,
                description: ultraCompact
                    ? "Search hidden tools; invoke matches via \(config.hostToolName)."
                    : "Search hidden/MCP tools by keyword and return matching names, descriptions, and schemas. Invoke any match via `\(config.hostToolName)` with `{\"name\": \"<tool_name>\", \"arguments\": {...}}`.",
                inputSchema: searchSchema
            ))
        }
        return result
    }

    private static func appendSchemaSearchText(_ schema: JSONValue, to parts: inout [String]) {
        guard case .object(let object) = schema else { return }
        if case .string(let description)? = object["description"] { parts.append(description) }
        if case .object(let properties)? = object["properties"] {
            for name in properties.keys.sorted() {
                parts.append(name)
                if let property = properties[name] { appendSchemaSearchText(property, to: &parts) }
            }
        }
        if let items = object["items"] { appendSchemaSearchText(items, to: &parts) }
        for key in ["anyOf", "oneOf", "allOf"] {
            if case .array(let variants)? = object[key] {
                for variant in variants { appendSchemaSearchText(variant, to: &parts) }
            }
        }
    }

    /// Deduplicate candidate tools by name, keeping the latest registration in
    /// the position of its last occurrence.
    private static func deduplicate(_ candidates: [MCPToolBudgetCandidate]) -> [MCPToolBudgetCandidate] {
        var lastIndexByName: [String: Int] = [:]
        for (idx, candidate) in candidates.enumerated() {
            lastIndexByName[candidate.tool.name] = idx
        }
        return candidates.enumerated().compactMap { idx, candidate in
            lastIndexByName[candidate.tool.name] == idx ? candidate : nil
        }
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let suffix = "…"
        let suffixBytes = suffix.utf8.count
        guard maxBytes > suffixBytes else {
            return String(text.utf8.prefix(maxBytes)) ?? ""
        }
        var bytes = 0
        var endIndex = text.startIndex
        for idx in text.indices {
            let charBytes = String(text[idx]).utf8.count
            if bytes + charBytes > maxBytes - suffixBytes { break }
            bytes += charBytes
            endIndex = text.index(after: idx)
        }
        return String(text[..<endIndex]) + suffix
    }
}
