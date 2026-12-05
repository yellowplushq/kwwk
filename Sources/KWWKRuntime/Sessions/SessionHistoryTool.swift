import Foundation
import KWWKAgent
import KWWKAI
import KWWKMCP

/// Built-in `session_history` tool allowing a newly rolled runtime segment to
/// query and paginate prior turns from `<sessionId>.kept.jsonl` on demand.
public enum SessionHistoryTool {
    public static let toolName = "session_history"
    public static let maxResponseBytes = 32 * 1024

    public static let schema: JSONValue = .object([
        "type": "object",
        "properties": .object([
            "offset": .object([
                "type": "integer",
                "description": "Zero-based starting turn index when paging forward (default 0).",
            ]),
            "limit": .object([
                "type": "integer",
                "description": "Maximum number of turns to return (default 20, max 100).",
            ]),
            "tail": .object([
                "type": "integer",
                "description": "Return the newest N turns instead of paging from offset.",
            ]),
            "query": .object([
                "type": "string",
                "description": "Optional keyword filter across prior turns.",
            ]),
            "include_segments": .object([
                "type": "boolean",
                "description": "Include runtime segment chain metadata in the response.",
            ]),
        ]),
    ])

    /// Build an `AgentTool` backed by `transcript` (and optional `chain`).
    public static func makeAgentTool(
        transcript: KeptTranscript,
        chain: RuntimeSessionChain? = nil
    ) -> AgentTool {
        AgentTool(
            name: toolName,
            label: "Session history",
            description: "Query and paginate prior conversation turns from earlier runtime segments.",
            parameters: schema
        ) { _, args, _, _ in
            let text = try await executeText(arguments: args, transcript: transcript, chain: chain)
            return AgentToolResult(content: [.text(TextContent(text: text))])
        }
    }

    /// Build a direct `MCPRegisteredTool` for `MCPLoopbackServer`.
    public static func makeMCPRegisteredTool(
        transcript: KeptTranscript,
        chain: RuntimeSessionChain? = nil,
        priority: Int = 100,
        pinDirect: Bool = true
    ) -> MCPRegisteredTool {
        let descriptor = MCPTool(
            name: toolName,
            description: "Query and paginate prior conversation turns from earlier runtime segments.",
            inputSchema: schema
        )
        return MCPRegisteredTool(
            descriptor: descriptor,
            priority: priority,
            pinDirect: pinDirect,
            lane: .concurrent,
            allowWhileHeld: true
        ) { args in
            let text = try await executeText(arguments: args, transcript: transcript, chain: chain)
            return .completed(MCPCallToolResult(content: [.text(text)], isError: false))
        }
    }

    private static func executeText(
        arguments: JSONValue,
        transcript: KeptTranscript,
        chain: RuntimeSessionChain?
    ) async throws -> String {
        let total = try await transcript.count()
        let limit: Int
        if case .int(let rawLimit)? = arguments["limit"], rawLimit > 0 {
            limit = min(rawLimit, 100)
        } else {
            limit = 20
        }

        let turns: [KeptTurn]
        if case .string(let query)? = arguments["query"],
           !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            turns = try await transcript.search(query: query, limit: limit)
        } else if case .int(let tailCount)? = arguments["tail"], tailCount > 0 {
            turns = try await transcript.tail(limit: min(tailCount, 100))
        } else {
            let offset: Int
            if case .int(let rawOffset)? = arguments["offset"], rawOffset >= 0 {
                offset = rawOffset
            } else {
                offset = 0
            }
            turns = try await transcript.read(offset: offset, limit: limit)
        }

        var lines: [String] = []
        let newestIndex = try await transcript.newestIndex()
        if let first = turns.first, let last = turns.last {
            let hasMore = newestIndex.map { last.index < $0 } ?? false
            lines.append("Session history: showing turns \(first.index)–\(last.index) of \(total) total (hasMore: \(hasMore)).")
        } else {
            lines.append("Session history: 0 matching turns (total: \(total)).")
        }

        if case .bool(true)? = arguments["include_segments"], let chain {
            let segments = (try? await chain.segments()) ?? []
            if !segments.isEmpty {
                lines.append("Segments:")
                for seg in segments {
                    lines.append("- [\(seg.runtimeId.rawValue)] model=\(seg.model) keptOffset=\(seg.keptOffset) session=\(seg.runtimeSessionId)")
                }
            }
        }

        for turn in turns {
            var header = "[\(turn.index)] \(turn.role.rawValue)"
            if let runtimeId = turn.runtimeId { header += " (\(runtimeId.rawValue))" }
            if let model = turn.model { header += " [\(model)]" }
            if let toolName = turn.toolName { header += " tool=\(toolName)" }
            lines.append("\(header): \(turn.text)")
        }

        var output = lines.joined(separator: "\n")
        if output.utf8.count > maxResponseBytes {
            let prefix = Data(output.utf8.prefix(maxResponseBytes - 64))
            output = String(decoding: prefix, as: UTF8.self) + "\n… [truncated; narrow offset/limit]"
        }
        return output
    }
}
