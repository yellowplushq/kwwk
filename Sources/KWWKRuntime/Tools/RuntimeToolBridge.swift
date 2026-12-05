import Foundation
import KWWKAgent
import KWWKAI
import KWWKMCP

/// Bridges host `AgentTool` instances onto an `MCPLoopbackServer` for external
/// CLI runtimes.
///
/// Key guarantees:
/// - Caller-controlled filtering (`filterForExternalRuntime`) prevents re-exporting
///   built-in coding, task, or subagent tools that external CLIs already provide
///   natively.
/// - Preserves multimodal `ToolResultBlock.image` blocks as base64 MCP image
///   content blocks.
/// - Applies per-tool `RuntimeToolPolicy` (serial lanes, priority, pinning,
///   held-draft interruption signals).
public enum RuntimeToolBridge {
    /// Built-in coding, background-task, and subagent tool names excluded by
    /// default when exposing host tools to an external coding CLI.
    public static let builtinCodingToolNames: Set<String> = [
        "bash",
        "read",
        "write",
        "edit",
        "grep",
        "find",
        "ls",
        "task_output",
        "task_poll",
        "task_stop",
        "task_list",
        "agent",
        "agent_send",
        "agent_history",
        "goal",
    ]

    /// Filter out built-in coding/task/subagent tools so an external CLI agent
    /// uses its own native coding tools while retaining host-specific tools.
    public static func filterForExternalRuntime(
        _ tools: [AgentTool],
        excludedNames: Set<String> = builtinCodingToolNames
    ) -> [AgentTool] {
        tools.filter { !excludedNames.contains($0.name) }
    }

    /// Convert a single `AgentTool` into a neutral `MCPRegisteredTool`.
    public static func makeRegisteredTool(
        from tool: AgentTool,
        policy: RuntimeToolPolicy = RuntimeToolPolicy(),
        holdDetector: (@Sendable (AgentToolResult) -> (held: Bool, interruptsDeferred: Bool, reason: String?)?)? = nil
    ) -> MCPRegisteredTool {
        let descriptor = MCPTool(
            name: tool.name,
            title: tool.label.isEmpty ? nil : tool.label,
            description: tool.description,
            inputSchema: tool.parameters
        )
        return MCPRegisteredTool(
            descriptor: descriptor,
            priority: policy.priority,
            pinDirect: policy.pinDirect,
            lane: policy.lane,
            allowWhileHeld: policy.allowWhileHeld,
            releasesHoldOnSuccess: policy.releasesHoldOnSuccess
        ) { arguments in
            let callId = "mcp-\(UUID().uuidString.lowercased())"
            let result = try await tool.execute(callId, arguments, nil, nil)
            let mcpResult = convertResult(result)

            if let detected = holdDetector?(result), detected.held {
                return MCPToolCallOutcome(
                    result: mcpResult,
                    isHeld: true,
                    interruptsDeferredTools: detected.interruptsDeferred,
                    heldReason: detected.reason
                )
            }
            if let detailsHold = extractHoldSignal(from: result.details, defaultInterrupt: policy.interruptsDeferredToolsOnHold) {
                return MCPToolCallOutcome(
                    result: mcpResult,
                    isHeld: true,
                    interruptsDeferredTools: detailsHold.interruptsDeferred,
                    heldReason: detailsHold.reason
                )
            }
            let releasesHold = extractReleasesHoldSignal(from: result.details)
            return .completed(mcpResult, releasesHold: releasesHold)
        }
    }

    /// Convert and register `[AgentTool]` onto `server` (replacing existing tools).
    public static func registerTools(
        _ tools: [AgentTool],
        policies: [String: RuntimeToolPolicy] = [:],
        defaultPolicy: RuntimeToolPolicy = RuntimeToolPolicy(),
        holdDetector: (@Sendable (AgentToolResult) -> (held: Bool, interruptsDeferred: Bool, reason: String?)?)? = nil,
        extraRegisteredTools: [MCPRegisteredTool] = [],
        on server: MCPLoopbackServer
    ) {
        var registered = tools.map { tool in
            makeRegisteredTool(
                from: tool,
                policy: policies[tool.name] ?? defaultPolicy,
                holdDetector: holdDetector
            )
        }
        registered.append(contentsOf: extraRegisteredTools)
        server.setTools(registered)
    }

    /// Convert `AgentToolResult` content blocks (including base64 images) into
    /// an MCP `MCPCallToolResult`.
    public static func convertResult(_ result: AgentToolResult) -> MCPCallToolResult {
        var blocks: [MCPContentBlock] = []
        blocks.reserveCapacity(result.content.count)
        for block in result.content {
            switch block {
            case .text(let text):
                blocks.append(.text(text.text))
            case .image(let image):
                blocks.append(.image(data: image.data, mimeType: image.mimeType))
            }
        }
        return MCPCallToolResult(
            content: blocks,
            structuredContent: result.details,
            isError: false
        )
    }

    /// Detect structured hold signals carried in `AgentToolResult.details`:
    /// `{"held": true, "interruptsDeferredTools": true, "heldReason": "..."}`.
    private static func extractHoldSignal(
        from details: JSONValue?,
        defaultInterrupt: Bool
    ) -> (interruptsDeferred: Bool, reason: String?)? {
        guard case .object(let obj)? = details else { return nil }
        let isHeld: Bool
        if case .bool(let flag)? = obj["held"] {
            isHeld = flag
        } else if case .bool(let flag)? = obj["isHeld"] {
            isHeld = flag
        } else {
            isHeld = false
        }
        guard isHeld else { return nil }

        let interrupt: Bool
        if case .bool(let flag)? = obj["interruptsDeferredTools"] {
            interrupt = flag
        } else if case .bool(let flag)? = obj["interruptDeferred"] {
            interrupt = flag
        } else {
            interrupt = defaultInterrupt
        }
        let reason: String?
        if case .string(let value)? = obj["heldReason"] {
            reason = value
        } else if case .string(let value)? = obj["reason"] {
            reason = value
        } else {
            reason = nil
        }
        return (interruptsDeferred: interrupt, reason: reason)
    }

    private static func extractReleasesHoldSignal(from details: JSONValue?) -> Bool {
        guard case .object(let obj)? = details else { return false }
        if case .bool(let flag)? = obj["releasesHold"] { return flag }
        return false
    }
}
