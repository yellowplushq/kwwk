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
/// - Applies per-tool `RuntimeToolPolicy` (serial lanes, priority, pinning).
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
        policy: RuntimeToolPolicy = RuntimeToolPolicy()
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
            deferToProxy: policy.deferToProxy,
            lane: policy.lane,
            validatesArguments: false
        ) { arguments in
            try Task.checkCancellation()
            let callId = "mcp-\(UUID().uuidString.lowercased())"
            let normalizedArgs = tool.normalizingBlankOptionalArguments(arguments)
            let validationErrors = JSONSchema.validateAll(normalizedArgs, against: tool.parameters)
            if !validationErrors.isEmpty {
                throw CodingToolError.invalidArgument(
                    "\(tool.name): \(JSONSchema.formatValidationErrors(validationErrors, schema: tool.parameters))"
                )
            }
            let validatedArgs = normalizedArgs
            let cancellation = CancellationHandle()
            let result = try await withTaskCancellationHandler {
                try await tool.execute(callId, validatedArgs, cancellation, nil)
            } onCancel: {
                cancellation.cancel()
            }
            return convertResult(result)
        }
    }

    /// Convert and register `[AgentTool]` onto `server` (replacing existing tools).
    public static func registerTools(
        _ tools: [AgentTool],
        policies: [String: RuntimeToolPolicy] = [:],
        defaultPolicy: RuntimeToolPolicy = RuntimeToolPolicy(),
        extraRegisteredTools: [MCPRegisteredTool] = [],
        on server: MCPLoopbackServer
    ) {
        var registered = tools.map { tool in
            makeRegisteredTool(
                from: tool,
                policy: policies[tool.name] ?? defaultPolicy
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
            case .audio(let audio):
                blocks.append(.audio(data: audio.data, mimeType: audio.mimeType))
            }
        }
        return MCPCallToolResult(
            content: blocks,
            structuredContent: result.details,
            isError: false
        )
    }
}
