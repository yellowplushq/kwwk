import Foundation
import KWWKAI

/// Budget controlling how much prior cross-runtime history `KWWKRuntime`
/// automatically loads when rolling into a new runtime segment without a
/// resumable native session.
public struct RuntimeHandoffBudget: Sendable, Hashable {
    /// Maximum UTF-8 byte budget for restoring prior turns directly into a
    /// `.native` `Agent`'s `messages` array (~32K tokens by default; native
    /// sessions cache the restored prefix on subsequent turns).
    public var nativeMaxBytes: Int

    /// Maximum UTF-8 byte budget for inline `<context_handoff>` text prepended
    /// to the first prompt of an external CLI/ACP runtime (~16K tokens by
    /// default).
    public var externalMaxBytes: Int

    /// Maximum UTF-8 bytes kept per tool/command output turn during handoff
    /// rendering (retains the tail so verdicts and errors are preserved without
    /// drowning out conversation turns).
    public var maxToolOutputBytes: Int

    /// Maximum UTF-8 bytes kept for any single user or assistant turn during
    /// handoff rendering.
    public var maxSingleTurnBytes: Int

    public static let `default` = RuntimeHandoffBudget()

    public init(
        nativeMaxBytes: Int = 128 * 1024,
        externalMaxBytes: Int = 64 * 1024,
        maxToolOutputBytes: Int = 2 * 1024,
        maxSingleTurnBytes: Int = 16 * 1024
    ) {
        self.nativeMaxBytes = max(1024, nativeMaxBytes)
        self.externalMaxBytes = max(1024, externalMaxBytes)
        self.maxToolOutputBytes = max(256, maxToolOutputBytes)
        self.maxSingleTurnBytes = max(512, maxSingleTurnBytes)
    }
}

/// Bounded chronological slice of prior `KeptTurn`s selected for a cross-runtime
/// context handoff.
public struct RuntimeHandoffSelection: Sendable, Hashable {
    /// Selected turns in chronological order (with oversized outputs pruned).
    public let turns: [KeptTurn]
    /// Total candidate turns considered before budget truncation.
    public let totalCandidateTurns: Int
    /// Number of older candidate turns omitted to fit within the byte budget.
    public let omittedCount: Int
    /// First logical turn index among candidate turns, if any.
    public let firstCandidateIndex: Int?
    /// On-disk archive path (`<sessionId>.kept.jsonl`) for verbatim fallback.
    public let archivePath: String
    /// Recorded runtime segments in the chain.
    public let segments: [RuntimeSessionSegment]
}

/// Runtime-layer context handoff builder for `RuntimeSessionChain`.
///
/// Replaces the legacy `session_history` tool by loading bounded prior
/// cross-runtime context directly inside the runtime layer:
/// - Into `.native` sessions as clean alternating `[Message]` entries.
/// - Into external CLI/ACP sessions (`.agy`, `.claudeCode`, `.codex`, custom
///   `ACPDriver`) as a one-shot `<context_handoff>` prefix on the first prompt.
/// - When older turns are omitted to stay within budget, includes a concise
///   pointer to the on-disk `.kept.jsonl` archive so any runtime can read
///   verbatim history with its built-in file tools if needed.
public enum RuntimeContextHandoff {
    public static let openTag = "<context_handoff>"
    public static let closeTag = "</context_handoff>"

    /// Select the newest candidate turns fitting within `maxBytes`, pruning
    /// oversized tool outputs (tail-preserved) and single turns.
    public static func selectTurns(
        from allTurns: [KeptTurn],
        afterIndex: Int? = nil,
        maxBytes: Int,
        maxToolOutputBytes: Int,
        maxSingleTurnBytes: Int,
        archivePath: String,
        segments: [RuntimeSessionSegment] = []
    ) -> RuntimeHandoffSelection {
        let candidates: [KeptTurn]
        if let afterIndex {
            candidates = allTurns.filter { $0.index >= afterIndex }
        } else {
            candidates = allTurns
        }
        guard !candidates.isEmpty else {
            return RuntimeHandoffSelection(
                turns: [],
                totalCandidateTurns: 0,
                omittedCount: 0,
                firstCandidateIndex: nil,
                archivePath: archivePath,
                segments: segments
            )
        }

        let budget = max(512, maxBytes)
        var selectedReversed: [KeptTurn] = []
        var usedBytes = 0

        for rawTurn in candidates.reversed() {
            let cleaned = stripNestedHandoffBlock(rawTurn.text)
            let boundedText: String
            if rawTurn.role == .toolResult {
                boundedText = truncateTailUTF8(cleaned, maxBytes: maxToolOutputBytes)
            } else {
                boundedText = truncateHeadUTF8(cleaned, maxBytes: maxSingleTurnBytes)
            }
            var turn = rawTurn
            turn.text = boundedText

            // Estimate framing overhead per rendered turn (~48 bytes).
            let cost = turn.text.utf8.count + (turn.toolName?.utf8.count ?? 0) + 48
            if !selectedReversed.isEmpty && usedBytes + cost > budget {
                break
            }
            if selectedReversed.isEmpty && cost > budget {
                let textBudget = max(128, budget - 64)
                turn.text = rawTurn.role == .toolResult
                    ? truncateTailUTF8(cleaned, maxBytes: textBudget)
                    : truncateHeadUTF8(cleaned, maxBytes: textBudget)
                selectedReversed.append(turn)
                usedBytes = budget
                break
            }
            selectedReversed.append(turn)
            usedBytes += cost
        }

        let selected = Array(selectedReversed.reversed())
        return RuntimeHandoffSelection(
            turns: selected,
            totalCandidateTurns: candidates.count,
            omittedCount: max(0, candidates.count - selected.count),
            firstCandidateIndex: candidates.first?.index,
            archivePath: archivePath,
            segments: segments
        )
    }

    /// Render a selected handoff slice as an inline `<context_handoff>` prompt
    /// prefix for external CLI/ACP runtimes.
    public static func renderInlinePrompt(selection: RuntimeHandoffSelection) -> String? {
        guard let first = selection.turns.first, let last = selection.turns.last else {
            return nil
        }

        var lines: [String] = [openTag]
        lines.append(
            "Prior conversation context from earlier runtime segments (showing turns \(first.index)–\(last.index) of \(selection.totalCandidateTurns))."
        )
        if selection.omittedCount > 0 {
            let omittedStart = selection.firstCandidateIndex ?? 0
            let omittedEnd = max(omittedStart, first.index - 1)
            lines.append(
                "Earlier turns (\(omittedStart)–\(omittedEnd), \(selection.omittedCount) omitted) were truncated to fit the handoff budget. Full transcript archive: \(selection.archivePath) (read it with file tools only if verbatim details are needed)."
            )
        }
        if !selection.segments.isEmpty {
            let trail = selection.segments.map { seg -> String in
                seg.model.isEmpty ? seg.runtimeId.rawValue : "\(seg.runtimeId.rawValue)(\(seg.model))"
            }.joined(separator: " -> ")
            lines.append("Segments: \(trail)")
        }
        lines.append("")

        for turn in selection.turns {
            let header: String
            switch turn.role {
            case .system:
                header = "[System]"
            case .user:
                header = "[User]"
            case .assistant:
                header = "[Assistant]"
            case .toolResult:
                let name = turn.toolName ?? "tool"
                header = "[Tool: \(name)]"
            }
            lines.append(header)
            lines.append(turn.text)
            lines.append("")
        }

        lines.append(closeTag)
        return lines.joined(separator: "\n")
    }

    /// Reconstruct a selected handoff slice as valid, strictly alternating
    /// `.user` / `.assistant` `Message` objects for `.native` `Agent` sessions.
    ///
    /// Never emits bare `.toolResult` messages (which lack matching `toolCallId`s
    /// and would be rejected by strict provider APIs). Tool turns are represented
    /// as `[Tool output: <name>]` user observation blocks merged cleanly into
    /// alternating turns.
    public static func renderNativeMessages(
        selection: RuntimeHandoffSelection,
        model: Model? = nil
    ) -> [Message] {
        guard let first = selection.turns.first, let last = selection.turns.last else {
            return []
        }

        let api = model?.api ?? "anthropic-messages"
        let provider = model?.provider ?? "anthropic"
        let fallbackModelId = model?.id ?? ""

        var headerLines: [String] = [
            "[Context handoff from earlier runtime segments: turns \(first.index)–\(last.index) of \(selection.totalCandidateTurns).]",
        ]
        if selection.omittedCount > 0 {
            let omittedStart = selection.firstCandidateIndex ?? 0
            let omittedEnd = max(omittedStart, first.index - 1)
            headerLines.append(
                "[Earlier turns \(omittedStart)–\(omittedEnd) (\(selection.omittedCount) omitted) archived at \(selection.archivePath) — read with file tools only if verbatim details are needed.]"
            )
        }
        let headerNote = headerLines.joined(separator: "\n")

        enum PendingRole { case user, assistant }
        var buckets: [(role: PendingRole, parts: [String], modelId: String, timestamp: Int64)] = []

        func appendBucket(role: PendingRole, text: String, modelId: String, timestamp: Int64) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if var lastBucket = buckets.last, lastBucket.role == role {
                lastBucket.parts.append(trimmed)
                lastBucket.timestamp = timestamp
                if !modelId.isEmpty { lastBucket.modelId = modelId }
                buckets[buckets.count - 1] = lastBucket
            } else {
                buckets.append((role: role, parts: [trimmed], modelId: modelId, timestamp: timestamp))
            }
        }

        for turn in selection.turns {
            switch turn.role {
            case .system:
                appendBucket(
                    role: .user,
                    text: "[System]\n\(turn.text)",
                    modelId: turn.model ?? fallbackModelId,
                    timestamp: turn.timestamp
                )
            case .user:
                appendBucket(
                    role: .user,
                    text: turn.text,
                    modelId: turn.model ?? fallbackModelId,
                    timestamp: turn.timestamp
                )
            case .assistant:
                appendBucket(
                    role: .assistant,
                    text: turn.text,
                    modelId: turn.model ?? fallbackModelId,
                    timestamp: turn.timestamp
                )
            case .toolResult:
                let name = turn.toolName ?? "tool"
                appendBucket(
                    role: .user,
                    text: "[Tool output: \(name)]\n\(turn.text)",
                    modelId: turn.model ?? fallbackModelId,
                    timestamp: turn.timestamp
                )
            }
        }

        guard !buckets.isEmpty else { return [] }

        // Ensure the sequence always starts with `.user` and carries the handoff header.
        if buckets[0].role == .user {
            buckets[0].parts.insert(headerNote, at: 0)
        } else {
            buckets.insert(
                (role: .user, parts: [headerNote], modelId: fallbackModelId, timestamp: first.timestamp),
                at: 0
            )
        }

        return buckets.map { bucket in
            let combined = bucket.parts.joined(separator: "\n\n")
            switch bucket.role {
            case .user:
                return .user(UserMessage(
                    content: [.text(TextContent(text: combined))],
                    timestamp: bucket.timestamp
                ))
            case .assistant:
                return .assistant(AssistantMessage(
                    content: [.text(TextContent(text: combined))],
                    api: api,
                    provider: provider,
                    model: bucket.modelId.isEmpty ? fallbackModelId : bucket.modelId,
                    usage: Usage(),
                    stopReason: .stop,
                    timestamp: bucket.timestamp
                ))
            }
        }
    }

    /// Append handoff messages onto an existing `.native` message list while
    /// preserving strict role alternation at the boundary.
    public static func mergeNativeMessages(
        existing: [Message],
        handoff: [Message]
    ) -> [Message] {
        guard !handoff.isEmpty else { return existing }
        guard !existing.isEmpty else { return handoff }

        var result = existing
        var remaining = handoff

        // If both sides meet on `.user`, merge the boundary `.user` messages so
        // strict user/assistant alternation is preserved.
        if case .user(let prevUser) = result.last,
           case .user(let firstHandoffUser) = remaining.first {
            let mergedContent = prevUser.content + [.text(TextContent(text: "\n\n"))] + firstHandoffUser.content
            result[result.count - 1] = .user(UserMessage(
                content: mergedContent,
                timestamp: firstHandoffUser.timestamp
            ))
            remaining.removeFirst()
        }

        result.append(contentsOf: remaining)
        return result
    }

    /// Prepend an inline handoff block to a user prompt cleanly.
    public static func prependInlineHandoff(_ handoff: String?, to text: String) -> String {
        guard let handoff, !handoff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return text
        }
        return "\(handoff)\n\n\(text)"
    }

    /// Strip any leading `<context_handoff>...</context_handoff>` wrapper so
    /// multi-hop switches (`native -> agy -> native -> agy`) never recursively
    /// nest handoff blocks.
    public static func stripNestedHandoffBlock(_ text: String) -> String {
        var remaining = text
        while true {
            let trimmed = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix(openTag),
                  let closeRange = trimmed.range(of: closeTag) else {
                return remaining
            }
            remaining = String(trimmed[closeRange.upperBound...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // MARK: - UTF-8 Safe Truncation

    static func truncateHeadUTF8(_ text: String, maxBytes: Int) -> String {
        let utf8 = Array(text.utf8)
        guard utf8.count > maxBytes else { return text }
        let suffix = "\n… [truncated]"
        let suffixBytes = suffix.utf8.count
        let target = max(0, maxBytes - suffixBytes)
        var cut = target
        while cut > 0 && (utf8[cut] & 0xC0) == 0x80 {
            cut -= 1
        }
        let prefix = String(decoding: utf8[..<cut], as: UTF8.self)
        return prefix + suffix
    }

    static func truncateTailUTF8(_ text: String, maxBytes: Int) -> String {
        let utf8 = Array(text.utf8)
        guard utf8.count > maxBytes else { return text }
        let prefix = "[truncated]\n"
        let prefixBytes = prefix.utf8.count
        let target = max(0, maxBytes - prefixBytes)
        var start = utf8.count - target
        while start < utf8.count && (utf8[start] & 0xC0) == 0x80 {
            start += 1
        }
        let tail = String(decoding: utf8[start...], as: UTF8.self)
        return prefix + tail
    }
}
