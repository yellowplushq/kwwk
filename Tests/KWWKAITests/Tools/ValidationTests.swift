import Foundation
import Testing
@testable import KWWKAI

@Suite("Tool argument validation")
struct ValidationTests {
    @Test("validateToolArguments passes through when schema allows it")
    func passthroughValid() throws {
        let tool = Tool(
            name: "echo",
            description: "Echo tool",
            parameters: [
                "type": "object",
                "properties": ["count": ["type": "number"]],
                "required": ["count"],
            ]
        )
        let call = ToolCall(id: "tool-1", name: "echo", arguments: ["count": 42])
        let validated = try validateToolArguments(tool: tool, toolCall: call)
        #expect(validated == .object(["count": 42]))
    }

    @Test("validateToolArguments rejects when required field is missing")
    func missingRequired() {
        let tool = Tool(
            name: "echo",
            description: "Echo tool",
            parameters: [
                "type": "object",
                "properties": ["count": ["type": "number"]],
                "required": ["count"],
            ]
        )
        let call = ToolCall(id: "tool-1", name: "echo", arguments: .object([:]))
        #expect(throws: JSONSchemaError.missingRequired(path: "$", key: "count")) {
            _ = try validateToolArguments(tool: tool, toolCall: call)
        }
    }

    @Test("validateToolArguments rejects when enum value is invalid")
    func enumViolation() {
        let tool = Tool(
            name: "op",
            description: "arith",
            parameters: [
                "type": "object",
                "properties": [
                    "op": ["type": "string", "enum": ["+", "-"]],
                ],
                "required": ["op"],
            ]
        )
        let call = ToolCall(id: "t", name: "op", arguments: ["op": "*"])
        #expect(throws: Error.self) {
            _ = try validateToolArguments(tool: tool, toolCall: call)
        }
    }

    @Test("validateToolArguments validates nested arrays")
    func nestedArrays() throws {
        let tool = Tool(
            name: "b",
            description: "batch",
            parameters: [
                "type": "object",
                "properties": [
                    "items": ["type": "array", "items": ["type": "string"]],
                ],
                "required": ["items"],
            ]
        )
        let goodCall = ToolCall(id: "t", name: "b", arguments: ["items": .array([.string("a")])])
        _ = try validateToolArguments(tool: tool, toolCall: goodCall)

        let badCall = ToolCall(id: "t", name: "b", arguments: ["items": .array([.int(1)])])
        #expect(throws: Error.self) {
            _ = try validateToolArguments(tool: tool, toolCall: badCall)
        }
    }

    @Test("validateAll collects all missing and invalid fields and formats a compact parameter summary")
    func validateAllAndFormatSummary() {
        let schema: JSONValue = [
            "type": "object",
            "properties": [
                "channel_id": ["type": "string"],
                "text": ["type": "string"],
                "priority": ["type": "integer"],
                "mode": ["type": "string", "enum": ["fast", "full"]],
            ],
            "required": ["channel_id", "text"],
        ]

        let errors = JSONSchema.validateAll(
            .object(["priority": .string("high"), "mode": .string("turbo")]),
            against: schema
        )
        #expect(errors.count == 4)
        #expect(errors.contains(.missingRequired(path: "$", key: "channel_id")))
        #expect(errors.contains(.missingRequired(path: "$", key: "text")))
        #expect(errors.contains(.typeMismatch(path: "$.priority", expected: "integer", got: "\"high\"")))
        #expect(errors.contains(.notInEnum(path: "$.mode", allowed: ["\"fast\"", "\"full\""])))

        let formatted = JSONSchema.formatValidationErrors(errors, schema: schema)
        #expect(formatted.contains("4 validation errors:"))
        #expect(formatted.contains("channel_id"))
        #expect(formatted.contains("text"))
        #expect(formatted.contains("$.priority"))
        #expect(formatted.contains("$.mode"))
        #expect(formatted.contains("Parameters — required: channel_id (string), text (string); optional:"))
    }

    @Test("closestToolNames ranks typos and partial names ahead of unrelated tools")
    func closestToolNamesRanking() {
        let candidates = ["bot_send_message", "bot_list_channels", "create_schedule", "open_preview"]
        let matches = JSONSchema.closestToolNames(for: "bot_send_mesage", in: candidates, limit: 2)
        #expect(matches.first == "bot_send_message")
        #expect(!matches.contains("open_preview"))
    }
}
