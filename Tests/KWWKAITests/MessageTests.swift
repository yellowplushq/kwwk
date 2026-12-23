import Foundation
import Testing
@testable import KWWKAI

@Suite("Message encoding")
struct MessageEncodingTests {

    @Test("user message with string content round-trips")
    func userRoundTrip() throws {
        let msg = Message.user(UserMessage(text: "hi", timestamp: 10))
        let data = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(Message.self, from: data)
        #expect(decoded == msg)
    }

    @Test("assistant message with mixed content blocks round-trips")
    func assistantRoundTrip() throws {
        let msg = Message.assistant(AssistantMessage(
            content: [
                .thinking(ThinkingContent(thinking: "ponder")),
                .text(TextContent(text: "answer")),
                .toolCall(ToolCall(id: "c-1", name: "noop", arguments: ["x": 1])),
            ],
            api: "faux",
            provider: "faux",
            model: "faux-1",
            stopReason: .toolUse,
            timestamp: 100
        ))
        let data = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(Message.self, from: data)
        #expect(decoded == msg)
    }

    @Test("tool result message round-trips")
    func toolResultRoundTrip() throws {
        let msg = Message.toolResult(ToolResultMessage(
            toolCallId: "c-1",
            toolName: "echo",
            content: [.text(TextContent(text: "done"))],
            isError: false,
            timestamp: 50
        ))
        let data = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(Message.self, from: data)
        #expect(decoded == msg)
    }
}

@Suite("Model cost calculation")
struct CostTests {
    @Test("calculateCost converts usage to USD according to per-1M-token pricing")
    func costCalc() {
        let model = Model(
            id: "priced",
            api: "faux",
            provider: "faux",
            cost: ModelCost(input: 3.0, output: 15.0, cacheRead: 0.3, cacheWrite: 3.75)
        )
        let usage = Usage(
            input: 1_000_000,
            output: 500_000,
            cacheRead: 250_000,
            cacheWrite: 100_000,
            totalTokens: 1_850_000
        )
        let cost = calculateCost(model: model, usage: usage)
        #expect(cost.input == 3.0)
        #expect(cost.output == 7.5)
        #expect(cost.cacheRead == 0.075)
        #expect(cost.cacheWrite == 0.375)
        #expect(cost.total == 10.95)
    }

    @Test("calculateCost applies the highest request-wide tier above its input threshold")
    func tieredCostCalc() {
        let model = Model(
            id: "tiered",
            api: "faux",
            provider: "faux",
            cost: ModelCost(
                input: 1,
                output: 2,
                cacheRead: 0.1,
                cacheWrite: 1.25,
                tiers: [
                    ModelCostTier(
                        inputTokensAbove: 200,
                        input: 3,
                        output: 6,
                        cacheRead: 0.3,
                        cacheWrite: 3.75
                    ),
                    ModelCostTier(
                        inputTokensAbove: 100,
                        input: 2,
                        output: 4,
                        cacheRead: 0.2,
                        cacheWrite: 2.5
                    ),
                ]
            )
        )

        let atThreshold = calculateCost(
            model: model,
            usage: Usage(input: 100, output: 1_000_000)
        )
        #expect(atThreshold.output == 2)

        let firstTier = calculateCost(
            model: model,
            usage: Usage(input: 50, output: 1_000_000, cacheRead: 51)
        )
        #expect(firstTier.input == 0.0001)
        #expect(firstTier.output == 4)
        #expect(firstTier.cacheRead == 0.0000102)

        let highestTier = calculateCost(
            model: model,
            usage: Usage(input: 50, output: 1_000_000, cacheRead: 51, cacheWrite: 100)
        )
        #expect(highestTier.input == 0.00015)
        #expect(highestTier.output == 6)
        #expect(highestTier.cacheRead == 0.0000153)
        #expect(highestTier.cacheWrite == 0.000375)
    }

    @Test("calculateCost bills 1h cache writes at 2.0x input rate and remaining 5m cache writes at cacheWrite rate")
    func cacheWrite1hCostCalc() {
        let model = Model(
            id: "claude",
            api: "anthropic-messages",
            provider: "anthropic",
            cost: ModelCost(
                input: 3.0,
                output: 15.0,
                cacheRead: 0.3,
                cacheWrite: 3.75,
                tiers: [
                    ModelCostTier(
                        inputTokensAbove: 200_000,
                        input: 6.0,
                        output: 22.5,
                        cacheRead: 0.6,
                        cacheWrite: 7.5
                    ),
                ]
            )
        )

        // Pure 1h cache write (within base tier): 100k * (2.0 * 3.0) / 1M = 0.60
        let pure1h = calculateCost(
            model: model,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 100_000, cacheWrite1h: 100_000)
        )
        #expect(abs(pure1h.cacheWrite - 0.60) < 1e-12)
        #expect(abs(pure1h.total - 0.60) < 1e-12)

        // Mixed 5m + 1h cache write (within base tier):
        // 60k * 3.75 / 1M = 0.225, 40k * 6.0 / 1M = 0.24 => 0.465
        let mixed = calculateCost(
            model: model,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 100_000, cacheWrite1h: 40_000)
        )
        #expect(abs(mixed.cacheWrite - 0.465) < 1e-12)
        #expect(abs(mixed.total - 0.465) < 1e-12)

        // Tiered pricing (> 200k inputTokens -> inputRate = 6.0, cacheWriteRate = 7.5):
        // 500k 5m * 7.5 / 1M = 3.75, 500k 1h * (2.0 * 6.0) / 1M = 6.0 => 9.75
        let tiered = calculateCost(
            model: model,
            usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 1_000_000, cacheWrite1h: 500_000)
        )
        #expect(abs(tiered.cacheWrite - 9.75) < 1e-12)
        #expect(abs(tiered.total - 9.75) < 1e-12)
    }
}
