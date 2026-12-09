import Foundation
import KWWKAI

/// Budget controlling how much prior conversation context `KWWKRuntime`
/// projects into a one-shot `<context_handoff>` prompt when rolling into an
/// external CLI/ACP runtime (`.agy`, `.claudeCode`, `.codex`, custom `ACPDriver`)
/// that cannot natively import a standard `kwwk` `SessionStore` transcript.
///
/// Note: `.native` sessions load the canonical `SessionStore` (`<sessionId>.jsonl`)
/// directly via `SessionStore.load(id:scope:.context)` with zero handoff loss.
public struct RuntimeHandoffBudget: Sendable, Hashable {
    /// Maximum UTF-8 byte budget for inline `<context_handoff>` text prepended
    /// to the first prompt of an external CLI/ACP runtime (~16K tokens default).
    public var externalMaxBytes: Int

    /// Maximum UTF-8 bytes kept per tool/command output block during handoff
    /// rendering (retains the tail so verdicts and errors are preserved without
    /// drowning out conversation turns).
    public var maxToolOutputBytes: Int

    /// Maximum UTF-8 bytes kept for any single user or assistant message during
    /// handoff rendering.
    public var maxSingleTurnBytes: Int

    public static let `default` = RuntimeHandoffBudget()

    public init(
        externalMaxBytes: Int = 64 * 1024,
        maxToolOutputBytes: Int = 2 * 1024,
        maxSingleTurnBytes: Int = 16 * 1024
    ) {
        self.externalMaxBytes = max(1024, externalMaxBytes)
        self.maxToolOutputBytes = max(256, maxToolOutputBytes)
        self.maxSingleTurnBytes = max(512, maxSingleTurnBytes)
    }
}

/// Normalized entry extracted from canonical `SessionStore` `Message`s for
/// external CLI/ACP inline handoff projection.
public struct RuntimeHandoffEntry: Sendable, Hashable {
    public let index: Int
    public let role: Role
    public let text: String
    public let toolName: String?

    public init(index: Int, role: Role, text: String, toolName: String? = nil) {
        self.index = index
        self.role = role
        self.text = text
        self.toolName = toolName
    }
}

/// Bounded chronological slice of canonical session entries selected for an
/// external runtime inline handoff.
public struct RuntimeHandoffSelection: Sendable, Hashable {
    public let entries: [RuntimeHandoffEntry]
    public let totalEntries: Int
    public let omittedCount: Int
    public let archivePath: String
    public let segments: [RuntimeSessionSegment]
}

/// Projects canonical `SessionStore` `[Message]` history into a bounded one-shot
/// `<context_handoff>` prompt prefix for external CLI/ACP runtimes.
///
/// When older messages are omitted to fit within `RuntimeHandoffBudget`, the
/// handoff header includes a pointer to the canonical `<sessionId>.jsonl` file
/// so external runtimes can inspect verbatim history with their built-in file
/// tools if needed.
public enum RuntimeContextHandoff {
    public static let openTag = "<context_handoff>"
    public static let closeTag = "</context_handoff>"

    /// Extract flattened handoff entries from canonical `SessionStore` messages.
    public static func extractEntries(from messages: [Message]) -> [RuntimeHandoffEntry] {
        var entries: [RuntimeHandoffEntry] = []
        entries.reserveCapacity(messages.count)
        var nextIndex = 0

        for message in messages {
            switch message {
            case .system:
                // System messages carry tool-declaration deltas, not conversation prose.
                continue

            case .user(let user):
                let text = user.content.compactMap { block -> String? in
                    if case .text(let c) = block { return c.text }
                    return nil
                }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                let cleaned = stripNestedHandoffBlock(text)
                guard !cleaned.isEmpty else { continue }
                entries.append(RuntimeHandoffEntry(index: nextIndex, role: .user, text: cleaned))
                nextIndex += 1

            case .assistant(let assistant):
                let text = assistant.content.compactMap { block -> String? in
                    if case .text(let c) = block { return c.text }
                    return nil
                }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    entries.append(RuntimeHandoffEntry(index: nextIndex, role: .assistant, text: text))
                    nextIndex += 1
                }

            case .toolResult(let tool):
                let text = tool.content.compactMap { block -> String? in
                    if case .text(let c) = block { return c.text }
                    return nil
                }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                entries.append(RuntimeHandoffEntry(
                    index: nextIndex,
                    role: .toolResult,
                    text: text,
                    toolName: tool.toolName
                ))
                nextIndex += 1
            }
        }
        return entries
    }

    /// Select the newest entries fitting within `budget.externalMaxBytes`.
    public static func selectEntries(
        from messages: [Message],
        budget: RuntimeHandoffBudget = .default,
        archivePath: String,
        segments: [RuntimeSessionSegment] = []
    ) -> RuntimeHandoffSelection {
        let all = extractEntries(from: messages)
        guard !all.isEmpty else {
            return RuntimeHandoffSelection(
                entries: [],
                totalEntries: 0,
                omittedCount: 0,
                archivePath: archivePath,
                segments: segments
            )
        }

        let maxBytes = max(512, budget.externalMaxBytes)
        var selectedReversed: [RuntimeHandoffEntry] = []
        var usedBytes = 0

        for raw in all.reversed() {
            let boundedText: String
            if raw.role == .toolResult {
                boundedText = truncateTailUTF8(raw.text, maxBytes: budget.maxToolOutputBytes)
            } else {
                boundedText = truncateHeadUTF8(raw.text, maxBytes: budget.maxSingleTurnBytes)
            }
            let entry = RuntimeHandoffEntry(
                index: raw.index,
                role: raw.role,
                text: boundedText,
                toolName: raw.toolName
            )
            let cost = entry.text.utf8.count + (entry.toolName?.utf8.count ?? 0) + 48
            if !selectedReversed.isEmpty && usedBytes + cost > maxBytes {
                break
            }
            if selectedReversed.isEmpty && cost > maxBytes {
                let textBudget = max(128, maxBytes - 64)
                let shrunk = raw.role == .toolResult
                    ? truncateTailUTF8(raw.text, maxBytes: textBudget)
                    : truncateHeadUTF8(raw.text, maxBytes: textBudget)
                selectedReversed.append(RuntimeHandoffEntry(
                    index: raw.index,
                    role: raw.role,
                    text: shrunk,
                    toolName: raw.toolName
                ))
                usedBytes = maxBytes
                break
            }
            selectedReversed.append(entry)
            usedBytes += cost
        }

        let selected = Array(selectedReversed.reversed())
        return RuntimeHandoffSelection(
            entries: selected,
            totalEntries: all.count,
            omittedCount: max(0, all.count - selected.count),
            archivePath: archivePath,
            segments: segments
        )
    }

    /// Render a selected handoff slice as an inline `<context_handoff>` prompt
    /// prefix for external CLI/ACP runtimes.
    public static func renderInlinePrompt(selection: RuntimeHandoffSelection) -> String? {
        guard let first = selection.entries.first, let last = selection.entries.last else {
            return nil
        }

        var lines: [String] = [openTag]
        lines.append(
            "Prior conversation context from earlier runtime segments (showing turns \(first.index)–\(last.index) of \(selection.totalEntries))."
        )
        if selection.omittedCount > 0 {
            let omittedEnd = max(0, first.index - 1)
            lines.append(
                "Earlier turns (0–\(omittedEnd), \(selection.omittedCount) omitted) were truncated to fit the handoff budget. Canonical session log: \(selection.archivePath) (read it with file tools only if verbatim details are needed)."
            )
        }
        if !selection.segments.isEmpty {
            let trail = selection.segments.map { seg -> String in
                seg.model.isEmpty ? seg.runtimeId.rawValue : "\(seg.runtimeId.rawValue)(\(seg.model))"
            }.joined(separator: " -> ")
            lines.append("Segments: \(trail)")
        }
        lines.append("")

        for entry in selection.entries {
            let header: String
            switch entry.role {
            case .system:
                header = "[System]"
            case .user:
                header = "[User]"
            case .assistant:
                header = "[Assistant]"
            case .toolResult:
                header = "[Tool: \(entry.toolName ?? "tool")]"
            }
            lines.append(header)
            lines.append(entry.text)
            lines.append("")
        }

        lines.append(closeTag)
        return lines.joined(separator: "\n")
    }

    /// Prepend an inline handoff block to a user prompt cleanly.
    public static func prependInlineHandoff(_ handoff: String?, to text: String) -> String {
        guard let handoff, !handoff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return text
        }
        return "\(handoff)\n\n\(text)"
    }

    /// Strip any leading `<context_handoff>...</context_handoff>` wrapper so
    /// multi-hop switches never recursively nest handoff blocks.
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
        let target = max(0, maxBytes - suffix.utf8.count)
        var cut = target
        while cut > 0 && (utf8[cut] & 0xC0) == 0x80 {
            cut -= 1
        }
        return String(decoding: utf8[..<cut], as: UTF8.self) + suffix
    }

    static func truncateTailUTF8(_ text: String, maxBytes: Int) -> String {
        let utf8 = Array(text.utf8)
        guard utf8.count > maxBytes else { return text }
        let prefix = "[truncated]\n"
        let target = max(0, maxBytes - prefix.utf8.count)
        var start = utf8.count - target
        while start < utf8.count && (utf8[start] & 0xC0) == 0x80 {
            start += 1
        }
        return prefix + String(decoding: utf8[start...], as: UTF8.self)
    }
}
