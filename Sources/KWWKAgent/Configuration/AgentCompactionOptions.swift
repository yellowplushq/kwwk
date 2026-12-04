import Foundation
import KWWKAI

/// How full the context must be before an opportunistic compaction (cold-cache
/// preflight or idle compaction) triggers.
public enum AgentCompactionThreshold: Sendable, Equatable {
    /// Fraction of the current model's context window, e.g. `0.5`.
    case ratio(Double)
    /// Absolute estimated prompt tokens, independent of the model's window —
    /// the natural unit when the concern is the cost of re-sending an uncached
    /// prompt.
    case tokens(Int)
    /// Fraction of the configured hard compaction threshold (for example
    /// `2.0 / 3.0` of `0.75` = `0.50`). Scales automatically when `threshold`
    /// is tuned.
    case fractionOfHard(Double)

    func isReached(by usage: AgentContextUsage, hardThreshold: Double? = nil) -> Bool {
        switch self {
        case .ratio(let ratio):
            guard ratio.isFinite, ratio > 0, usage.window > 0 else { return false }
            return usage.ratio >= ratio
        case .tokens(let tokens):
            return tokens > 0 && usage.tokens >= tokens
        case .fractionOfHard(let fraction):
            guard fraction.isFinite, fraction > 0,
                  let hard = hardThreshold, hard.isFinite, hard > 0,
                  usage.window > 0 else { return false }
            return usage.ratio >= hard * fraction
        }
    }
}

/// Controls when provider-native compaction (Anthropic `compact_20260112`,
/// OpenAI/Codex `/responses/compact`) is attempted before falling back to the
/// local pruned summary path.
public enum AgentNativeCompactionPolicy: Sendable, Equatable {
    /// Use native compaction while the prompt cache is still warm (hitting the
    /// cached prefix cheaply), and switch to the local pruned uncached summary
    /// once the cache is cold or no prompt cache is assumed.
    case warmCacheOnly
    /// Attempt native compaction whenever `config.useNativeCompaction` is true,
    /// regardless of cache warmth.
    case always
    /// Always use the local summary path.
    case never
}

/// Describes the prompt-cache lifetime that cold-cache wake and pre-expiry idle
/// compaction align with.
public struct AgentPromptCachePolicy: Sendable, Equatable {
    public enum TTLSource: Sendable, Equatable {
        /// Derive the TTL from `model.promptCache` via
        /// `SessionRouteCoordinator.cacheTTLSeconds(for:retention:)`.
        case modelDefault(retention: CacheRetention? = nil)
        /// Use an explicit TTL in seconds regardless of catalog metadata.
        case fixed(TimeInterval)
        /// No prompt cache is assumed; cache-based triggers do not arm and
        /// `.warmCacheOnly` falls back to the local summary path.
        case none
    }

    public var ttl: TTLSource
    /// Margin added after `ttl` before the prompt cache is treated as expired
    /// on wake (default `30s`, e.g. `300s + 30s = 330s`).
    public var expiryMargin: TimeInterval

    public init(
        ttl: TTLSource = .modelDefault(),
        expiryMargin: TimeInterval = 30
    ) {
        self.ttl = ttl
        self.expiryMargin = expiryMargin
    }

    /// Effective prompt-cache TTL in seconds for `model`, or `nil` when `.none`.
    public func resolvedTTLSeconds(for model: Model) -> TimeInterval? {
        switch ttl {
        case .modelDefault(let retention):
            let seconds = SessionRouteCoordinator.cacheTTLSeconds(for: model, retention: retention)
            return seconds.isFinite && seconds > 0 ? seconds : nil
        case .fixed(let seconds):
            return seconds.isFinite && seconds > 0 ? seconds : nil
        case .none:
            return nil
        }
    }

    /// Seconds after the last assistant reply at which the cache counts as
    /// cold (`resolvedTTLSeconds + expiryMargin`), or `nil` when `.none`.
    public func coldThresholdSeconds(for model: Model) -> TimeInterval? {
        guard let base = resolvedTTLSeconds(for: model) else { return nil }
        let margin = expiryMargin.isFinite ? max(0, expiryMargin) : 0
        return base + margin
    }
}

/// Proactive compaction right after a run finishes if the transcript is already
/// at or above `AgentCompactionOptions.threshold` (so the next turn would be
/// forced to compact anyway).
public struct AgentPostRunCompaction: Sendable, Equatable {
    /// Short debounce before starting post-run compaction so an immediate
    /// follow-up message from the user isn't raced unnecessarily.
    public var debounce: TimeInterval

    public init(debounce: TimeInterval = 3) {
        self.debounce = debounce
    }
}

/// Idle-time background compaction schedule.
public struct AgentIdleCompactionPolicy: Sendable, Equatable {
    public enum Schedule: Sendable, Equatable {
        /// Start computing in the background `leadTime` seconds before the
        /// model's prompt cache is due to expire (e.g. `300s - 45s = 255s`).
        /// Set `maxDelay` when the host has an earlier sleep/shutdown deadline
        /// (for example a cloud sandbox that parks after `300s` of inactivity
        /// can pass `maxDelay: 240` so compaction finishes before shutdown).
        case beforeCacheExpiry(leadTime: TimeInterval = 45, maxDelay: TimeInterval? = nil)
        /// Compact after `delay` seconds of inactivity since the last run or
        /// `noteIdleActivity()` call.
        case afterIdle(TimeInterval)
    }

    public var schedule: Schedule

    public init(schedule: Schedule = .beforeCacheExpiry()) {
        self.schedule = schedule
    }
}

/// Unified compaction configuration for `Agent`, composed from independent
/// switches with conservative defaults:
///
/// - By default, only `preflight` (at `threshold = 0.75`, input-budget guard,
///   and one-shot `ProviderContextOverflow` recovery) is enabled;
///   `coldCacheOnWake`, `postRun`, and `idle` are off so an agent never
///   compacts in the background unless explicitly enabled.
/// - Background compaction (`postRun` and `idle`) computes off-lock and commits
///   atomically via revision CAS. If a foreground prompt arrives while a
///   background compaction is in flight, a warm-cache turn cancels it
///   immediately, while a cold-cache or over-threshold turn single-flight joins
///   it without issuing a second LLM summary.
public struct AgentCompactionOptions: Sendable {
    // MARK: Thresholds

    /// High-water mark as a fraction of the model's context window (default
    /// `0.75`). Used by ratio-based `preflight` and `postRun`. `nil` disables
    /// ratio-based triggers while leaving input-budget blocking preflight and
    /// provider-overflow recovery controlled by `preflight`.
    public var threshold: Double?

    /// Lower watermark shared by `coldCacheOnWake` and `idle` compaction
    /// (default `2/3` of `threshold`, i.e. `50%` when `threshold` is `0.75`).
    public var opportunisticThreshold: AgentCompactionThreshold

    // MARK: Trigger switches

    /// Synchronous preflight compaction at `threshold`, plus input-budget
    /// protection and one-shot `ProviderContextOverflow` recovery. Default: `true`.
    public var preflight: Bool

    /// Synchronous compaction before a wake request when the prompt cache has
    /// expired (`promptCache.coldThresholdSeconds`) and usage reached
    /// `opportunisticThreshold`. Default: `false`.
    public var coldCacheOnWake: Bool

    /// Asynchronous compaction right after a run settles if usage already
    /// reached `threshold`. Default: `nil` (off).
    public var postRun: AgentPostRunCompaction?

    /// Asynchronous compaction while idle. Default: `nil` (off).
    public var idle: AgentIdleCompactionPolicy?

    // MARK: Strategy, cache awareness, and host hooks

    /// Prompt-cache lifetime used by `coldCacheOnWake`, `.beforeCacheExpiry`,
    /// and `.warmCacheOnly`.
    public var promptCache: AgentPromptCachePolicy

    /// When to attempt provider-native compaction before falling back to the
    /// local pruned summary. Default: `.warmCacheOnly`.
    public var nativePolicy: AgentNativeCompactionPolicy

    /// Optional model dedicated to generating compaction summaries. `nil`
    /// follows the live conversation model dynamically.
    public var summaryModel: Model?

    /// Underlying summary / retention / retry tuning.
    public var config: AgentContextCompactionConfig

    /// Active background-task manager (background compaction defers while
    /// tasks are running for this session).
    public var backgroundManager: BackgroundTaskManager?

    /// Host veto consulted before starting any background compaction (`idle`
    /// and `postRun`). Return `false` to defer (for example while a user has an
    /// unsent draft or an open dialog).
    public var canCompact: (@Sendable () async -> Bool)?

    public init(
        threshold: Double? = 0.75,
        opportunisticThreshold: AgentCompactionThreshold = .fractionOfHard(2.0 / 3.0),
        preflight: Bool = true,
        coldCacheOnWake: Bool = false,
        postRun: AgentPostRunCompaction? = nil,
        idle: AgentIdleCompactionPolicy? = nil,
        promptCache: AgentPromptCachePolicy = .init(),
        nativePolicy: AgentNativeCompactionPolicy = .warmCacheOnly,
        summaryModel: Model? = nil,
        config: AgentContextCompactionConfig = .init(),
        backgroundManager: BackgroundTaskManager? = nil,
        canCompact: (@Sendable () async -> Bool)? = nil
    ) {
        self.threshold = threshold
        self.opportunisticThreshold = opportunisticThreshold
        self.preflight = preflight
        self.coldCacheOnWake = coldCacheOnWake
        self.postRun = postRun
        self.idle = idle
        self.promptCache = promptCache
        self.nativePolicy = nativePolicy
        self.summaryModel = summaryModel
        self.config = config
        self.backgroundManager = backgroundManager
        self.canCompact = canCompact
    }

    /// Derive a subagent compaction policy from a parent agent's configuration.
    /// Subagents are short-lived and inherit only the compaction strategy and
    /// mandatory preflight/overflow safety net — never cold-cache, post-run,
    /// idle triggers, or host UI vetoes.
    public func forSubagent(
        backgroundManager: BackgroundTaskManager? = nil
    ) -> AgentCompactionOptions {
        AgentCompactionOptions(
            threshold: threshold,
            opportunisticThreshold: opportunisticThreshold,
            preflight: preflight,
            coldCacheOnWake: false,
            postRun: nil,
            idle: nil,
            promptCache: promptCache,
            nativePolicy: nativePolicy,
            summaryModel: summaryModel,
            config: config,
            backgroundManager: backgroundManager,
            canCompact: nil
        )
    }

    func isHardThresholdReached(by usage: AgentContextUsage) -> Bool {
        guard let threshold, threshold.isFinite, threshold > 0, usage.window > 0 else {
            return false
        }
        return usage.ratio >= threshold
    }

    func isOpportunisticThresholdReached(by usage: AgentContextUsage) -> Bool {
        opportunisticThreshold.isReached(by: usage, hardThreshold: threshold)
    }
}
