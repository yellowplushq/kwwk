import Foundation
import KWWKAI
import KWWKAgent

/// CLI-side knobs for the agent's idle compaction (`AgentCompactionOptions.idle`).
/// Off by default; enabled with `--idle-compact` or `/idle-compact on`.
struct IdleCompactionSettings: Equatable, Sendable {
    static let delayRange = 60...3600
    static let defaultThreshold = AgentCompactionThreshold.ratio(0.5)
    static let defaultDelaySeconds = 300

    var enabled: Bool
    var threshold: AgentCompactionThreshold
    private(set) var delaySeconds: Int

    init(
        enabled: Bool = false,
        threshold: AgentCompactionThreshold = IdleCompactionSettings.defaultThreshold,
        delaySeconds: Int = IdleCompactionSettings.defaultDelaySeconds
    ) {
        self.enabled = enabled
        self.threshold = threshold
        self.delaySeconds = Self.clampDelay(delaySeconds)
    }

    mutating func setDelay(seconds: Int) {
        delaySeconds = Self.clampDelay(seconds)
    }

    static func clampDelay(_ seconds: Int) -> Int {
        min(max(seconds, delayRange.lowerBound), delayRange.upperBound)
    }

    init(_ compaction: AgentCompactionOptions?, model: Model? = nil) {
        guard let compaction, let idle = compaction.idle else {
            self.init(enabled: false)
            return
        }
        let delay: TimeInterval
        switch idle.schedule {
        case .afterIdle(let seconds):
            delay = seconds
        case .beforeCacheExpiry(let leadTime, let maxDelay):
            let ttl = model.flatMap { compaction.promptCache.resolvedTTLSeconds(for: $0) }
                ?? SessionRouteCoordinator.defaultCacheTTLSeconds
            let preExpiry = max(0, ttl - max(0, leadTime))
            delay = maxDelay.map { min(preExpiry, max(0, $0)) } ?? preExpiry
        }
        self.init(
            enabled: true,
            threshold: compaction.opportunisticThreshold,
            delaySeconds: Int(delay)
        )
    }

    /// Apply these CLI idle-compaction settings onto `agent.compaction`,
    /// preserving preflight threshold, summary model, and other knobs.
    func apply(
        to agent: Agent,
        canCompact: (@Sendable () async -> Bool)?
    ) {
        if enabled {
            var updated = agent.compaction ?? AgentCompactionOptions(threshold: nil, preflight: false)
            updated.opportunisticThreshold = threshold
            updated.idle = AgentIdleCompactionPolicy(schedule: .afterIdle(TimeInterval(delaySeconds)))
            updated.canCompact = canCompact
            agent.compaction = updated
        } else if var existing = agent.compaction {
            existing.idle = nil
            if !existing.preflight && !existing.coldCacheOnWake && existing.postRun == nil && existing.summaryModel == nil {
                agent.compaction = nil
            } else {
                agent.compaction = existing
            }
        }
    }

    var summary: String {
        guard enabled else { return "off" }
        let level: String
        switch threshold {
        case .ratio(let ratio): level = "\(Int((ratio * 100).rounded()))% ctx"
        case .tokens(let tokens): level = "\(formatIdleTokens(tokens)) tokens"
        case .fractionOfHard(let fraction): level = "\(Int((fraction * 100).rounded()))% of hard"
        }
        return "on · at \(level) · after \(formatIdleDelay(delaySeconds)) idle"
    }
}

func formatIdleDelay(_ seconds: Int) -> String {
    if seconds % 3600 == 0 { return "\(seconds / 3600)h" }
    if seconds % 60 == 0 { return "\(seconds / 60)m" }
    return "\(seconds)s"
}

/// Parse a delay such as `300`, `90s`, `5m`, or `1h` into seconds.
func parseIdleDelay(_ raw: String) -> Int? {
    let text = raw.lowercased()
    guard let last = text.last else { return nil }
    let multiplier: Int
    let digits: Substring
    switch last {
    case "s": multiplier = 1; digits = text.dropLast()
    case "m": multiplier = 60; digits = text.dropLast()
    case "h": multiplier = 3600; digits = text.dropLast()
    default: multiplier = 1; digits = Substring(text)
    }
    guard let value = Int(digits), value > 0 else { return nil }
    let (seconds, overflow) = value.multipliedReportingOverflow(by: multiplier)
    return overflow ? nil : seconds
}

func formatIdleTokens(_ tokens: Int) -> String {
    tokens % 1000 == 0 ? "\(tokens / 1000)k" : "\(tokens)"
}

/// Parse a threshold: `50%`, `50`, or `0.5` is a window ratio; a `k` suffix
/// (`150k`, `1.5k`) is an absolute token count. Bare numbers of 100 or more
/// are left for the delay parser.
func parseIdleThreshold(_ raw: String) -> AgentCompactionThreshold? {
    let text = raw.lowercased()
    if text.hasSuffix("k") {
        guard let value = Double(text.dropLast()), value.isFinite, value > 0,
              value < 1_000_000 else { return nil }
        return .tokens(Int((value * 1000).rounded()))
    }
    let isPercent = text.hasSuffix("%")
    guard let value = Double(isPercent ? String(text.dropLast()) : text), value.isFinite else {
        return nil
    }
    let ratio = (isPercent || value > 1) ? value / 100 : value
    return (ratio > 0 && ratio < 1) ? .ratio(ratio) : nil
}
