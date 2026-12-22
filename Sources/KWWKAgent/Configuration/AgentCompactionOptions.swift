import Foundation
import KWWKAI

/// How full the context must be before an opportunistic compaction (cold-cache
/// preflight or idle compaction) triggers.
public enum AgentCompactionThreshold: Sendable, Equatable {
    /// Fraction of the current model's context window, e.g. `0.5`.
    case ratio(Double)
    /// Absolute estimated prompt tokens, independent of the model's window.
    case tokens(Int)
    /// Fraction of `AgentCompactionOptions.threshold` (for example `0.8`
    /// of `0.75` = `0.60`). Scales automatically when `threshold` is tuned.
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
            return Double(usage.tokens) >= (Double(usage.window) * hard) * fraction
        }
    }
}

/// Controls when provider-native compaction (Anthropic `compact_20260112`,
/// OpenAI/Codex `/responses/compact`) is attempted before falling back to the
/// local pruned summary path.
public enum AgentNativeCompactionPolicy: Sendable, Equatable {
    /// Use native compaction while the prompt cache is still warm, and switch
    /// to the local pruned summary once the cache is cold or no cache is assumed.
    case warmCacheOnly
    /// Attempt native compaction whenever `config.useNativeCompaction` is true.
    case always
    /// Always use the local summary path.
    case never
}

/// Prompt-cache lifetime used by cold-cache wake, pre-expiry idle compaction,
/// and `.warmCacheOnly`.
public struct AgentPromptCachePolicy: Sendable, Equatable {
    public enum TTLSource: Sendable, Equatable {
        /// Derive the TTL from `model.promptCache` via
        /// `SessionRouteCoordinator.cacheTTLSeconds(for:retention:)`.
        case modelDefault(retention: CacheRetention? = nil)
        /// Use an explicit TTL in seconds regardless of catalog metadata.
        case fixed(TimeInterval)
        /// No prompt cache is assumed; cache-based triggers stay inactive and
        /// `.warmCacheOnly` falls back to the local summary path.
        case none
    }

    public var ttl: TTLSource
    /// Margin added after `ttl` before the prompt cache is treated as cold
    /// (default `30s`, e.g. `300s + 30s = 330s`).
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

/// Proactive compaction right after a run settles if usage already reached
/// `AgentCompactionOptions.threshold`.
public struct AgentPostRunCompaction: Sendable, Equatable {
    /// Short debounce before starting post-run compaction so an immediate
    /// follow-up message from the user isn't raced unnecessarily.
    public var debounce: TimeInterval

    public init(debounce: TimeInterval = 3) {
        self.debounce = debounce
    }
}

/// Idle-time background compaction schedule.
public enum AgentIdleCompactionSchedule: Sendable, Equatable {
    /// Start compacting `leadTime` seconds before the model's prompt cache is
    /// due to expire (e.g. `300s - 45s = 255s`). Set `maxDelay` when the host
    /// has an earlier sleep/shutdown deadline (e.g. `240` for a 300s pod TTL).
    case beforeCacheExpiry(leadTime: TimeInterval = 45, maxDelay: TimeInterval? = nil)
    /// Compact after `delay` seconds of inactivity since the last run or
    /// `noteIdleActivity()` call.
    case afterIdle(TimeInterval)
}

/// Controls reasoning effort sent on compaction summary requests.
public enum AgentCompactionSummaryReasoning: Sendable, Equatable {
    /// Mirror the live agent's effective reasoning (gated on the summary
    /// model's `reasoning` capability). Default behavior.
    case inherit
    /// Explicitly disable reasoning (`nil`) on compaction summary requests,
    /// even when the live agent has thinking enabled. Useful for dedicated
    /// summary models that would otherwise spend tens of thousands of tokens
    /// on reasoning chains.
    case off
    /// Request a specific reasoning level (still gated on the summary model's
    /// `reasoning` capability).
    case level(ReasoningLevel)
}

/// Unified compaction configuration for `Agent`, composed from orthogonal
/// switches with conservative defaults:
///
/// - By default, only `preflight` (at `threshold = 0.75`, input-budget guard,
///   and one-shot `ProviderContextOverflow` recovery) is enabled;
///   `coldCacheOnWake`, `postRun`, and `idle` are off unless opted in.
/// - Background compaction (`postRun` and `idle`) executes under
///   `Agent.withMaintenance`, sharing the agent's single exclusive ownership
///   model with `retire()`, `waitForIdle()`, `SessionRecorder`, and
///   `resumeQueuedWork()`.
public struct AgentCompactionOptions: Sendable {
    /// High-water mark as a fraction of the model's context window (default
    /// `0.75`). Used by ratio-based `preflight` and `postRun`. `nil` disables
    /// ratio-based triggers while leaving input-budget blocking preflight and
    /// provider-overflow recovery controlled by `preflight`.
    public var threshold: Double?

    /// Lower watermark shared by `coldCacheOnWake` and `idle` compaction
    /// (default `4/5` of `threshold`, i.e. `60%` when `threshold` is `0.75`).
    public var opportunisticThreshold: AgentCompactionThreshold

    /// Synchronous preflight compaction at `threshold`, plus input-budget
    /// protection and one-shot `ProviderContextOverflow` recovery. Default: `true`.
    public var preflight: Bool

    /// Synchronous compaction on wake when the prompt cache has expired
    /// (`promptCache.coldThresholdSeconds`) and usage reached
    /// `opportunisticThreshold`. Default: `false`.
    public var coldCacheOnWake: Bool

    /// Background compaction right after a run settles if usage already
    /// reached `threshold`. Default: `nil` (off).
    public var postRun: AgentPostRunCompaction?

    /// Background compaction while idle. Default: `nil` (off).
    public var idle: AgentIdleCompactionSchedule?

    /// Prompt-cache lifetime used by `coldCacheOnWake`, `.beforeCacheExpiry`,
    /// and `.warmCacheOnly`.
    public var promptCache: AgentPromptCachePolicy

    /// When to attempt provider-native compaction before falling back to the
    /// local pruned summary. Default: `.warmCacheOnly`.
    public var nativePolicy: AgentNativeCompactionPolicy

    /// Optional model dedicated to generating compaction summaries. `nil`
    /// follows the live conversation model dynamically.
    public var summaryModel: Model?

    /// Reasoning policy for compaction summary requests. Defaults to `.inherit`
    /// (mirrors the live agent's thinking level, gated on the summary model's
    /// capability). Set `.off` to explicitly suppress reasoning on dedicated
    /// summary models.
    public var summaryReasoning: AgentCompactionSummaryReasoning

    /// Optional explicit output token cap (`maxTokens`) applied to compaction
    /// summary calls (e.g. `8192` for a dedicated summary model). When `nil` or
    /// `<= 0`, falls back to `config.summaryMaxTokens`. When falling back from
    /// a failed dedicated `summaryModel` to the conversation model, this
    /// dedicated override is NOT applied to the conversation model.
    public var summaryMaxTokens: Int?

    /// When `summaryModel` is configured and differs from the live conversation
    /// model, automatically fall back to the conversation model (using the
    /// conversation model's own reasoning and `config`) if the dedicated
    /// `summaryModel` fails with a non-cancellation error. Default: `true`.
    public var fallbackToConversationModelOnSummaryFailure: Bool

    /// Underlying summary / retention / retry tuning.
    public var config: AgentContextCompactionConfig

    /// Active background-task manager (background compaction defers while
    /// tasks are running for this session).
    public var backgroundManager: BackgroundTaskManager?

    /// Host veto consulted before starting any background compaction (`idle`
    /// and `postRun`). Return `false` to defer (e.g. unsent draft or dialog).
    public var canCompact: (@Sendable () async -> Bool)?

    public init(
        threshold: Double? = 0.75,
        opportunisticThreshold: AgentCompactionThreshold = .fractionOfHard(0.8),
        preflight: Bool = true,
        coldCacheOnWake: Bool = false,
        postRun: AgentPostRunCompaction? = nil,
        idle: AgentIdleCompactionSchedule? = nil,
        promptCache: AgentPromptCachePolicy = .init(),
        nativePolicy: AgentNativeCompactionPolicy = .warmCacheOnly,
        summaryModel: Model? = nil,
        config: AgentContextCompactionConfig = .init(),
        backgroundManager: BackgroundTaskManager? = nil,
        canCompact: (@Sendable () async -> Bool)? = nil,
        summaryReasoning: AgentCompactionSummaryReasoning = .inherit,
        summaryMaxTokens: Int? = nil,
        fallbackToConversationModelOnSummaryFailure: Bool = true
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
        self.summaryReasoning = summaryReasoning
        self.summaryMaxTokens = summaryMaxTokens
        self.fallbackToConversationModelOnSummaryFailure = fallbackToConversationModelOnSummaryFailure
    }

    /// Derive a subagent compaction policy from a parent agent's configuration:
    /// keeps preflight/overflow safety net and summary strategy while stripping
    /// cold-cache, post-run, idle triggers, and host UI vetoes.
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
            canCompact: nil,
            summaryReasoning: summaryReasoning,
            summaryMaxTokens: summaryMaxTokens,
            fallbackToConversationModelOnSummaryFailure: fallbackToConversationModelOnSummaryFailure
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
