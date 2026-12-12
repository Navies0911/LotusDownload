import Foundation

/// Throughput & error-rate driven adaptive concurrency controller (AIMD + hill-climbing with hysteresis).
/// Avoids blindly spawning connections when bandwidth is saturated or servers throttle (429/503).
public final class AdaptiveConcurrencyController: @unchecked Sendable {
    public enum AdjustmentReason: String, Sendable {
        case fixedMode
        case cooldown
        case throttleDecrease
        case errorDecrease
        case throughputGainScaleUp
        case throughputDegradedStepBack
        case plateauHold
        case nearCompletionHold
        case unchanged
    }

    public struct EvaluationOutcome: Sendable, Equatable {
        public let targetConnections: Int
        public let changed: Bool
        public let reason: AdjustmentReason

        public init(targetConnections: Int, changed: Bool, reason: AdjustmentReason) {
            self.targetConnections = targetConnections
            self.changed = changed
            self.reason = reason
        }
    }

    private let lock = NSLock()
    public let maxConnections: Int
    public let isAdaptive: Bool

    private var currentTarget: Int
    private var lastEvaluationAt: Date
    private var cooldownUntil: Date
    private var ewmaThroughput: Double = 0
    private var preScaleThroughput: Double?
    private var preScaleTarget: Int?
    private var awaitingScaleValidation: Bool = false
    private var windowTransientErrors: Int = 0
    private var windowRateLimits: Int = 0
    private var evaluationInterval: TimeInterval

    public init(
        maxConnections: Int,
        isAdaptive: Bool,
        initialFileSize: Int64? = nil,
        evaluationInterval: TimeInterval = 1.0,
        now: Date = Date()
    ) {
        let clampedMax = max(1, min(32, maxConnections))
        self.maxConnections = clampedMax
        self.isAdaptive = isAdaptive
        self.evaluationInterval = max(0.2, evaluationInterval)
        self.lastEvaluationAt = now
        self.cooldownUntil = .distantPast

        if !isAdaptive {
            self.currentTarget = clampedMax
        } else if let size = initialFileSize, size > 0 && size < 8 * 1024 * 1024 {
            self.currentTarget = min(clampedMax, 2)
        } else {
            self.currentTarget = min(clampedMax, 4)
        }
    }

    public var targetConnections: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentTarget
    }

    /// Immediate multiplicative decrease on HTTP 429 or 503 throttling.
    @discardableResult
    public func recordRateLimit(retryAfterSeconds: TimeInterval?, now: Date = Date()) -> EvaluationOutcome {
        lock.lock()
        defer { lock.unlock() }

        windowRateLimits += 1
        guard isAdaptive else {
            return EvaluationOutcome(targetConnections: currentTarget, changed: false, reason: .fixedMode)
        }

        let previous = currentTarget
        let reduced = max(1, currentTarget / 2)
        currentTarget = reduced
        awaitingScaleValidation = false
        preScaleThroughput = nil
        preScaleTarget = nil

        let cooldownDuration = max(4.0, min(60.0, (retryAfterSeconds ?? 4.0) * 1.5))
        cooldownUntil = max(cooldownUntil, now.addingTimeInterval(cooldownDuration))
        lastEvaluationAt = now

        return EvaluationOutcome(
            targetConnections: currentTarget,
            changed: currentTarget != previous,
            reason: .throttleDecrease
        )
    }

    /// Tracks transient network errors; decreases concurrency if errors cluster in a window.
    @discardableResult
    public func recordTransientError(now: Date = Date()) -> EvaluationOutcome {
        lock.lock()
        defer { lock.unlock() }

        windowTransientErrors += 1
        guard isAdaptive else {
            return EvaluationOutcome(targetConnections: currentTarget, changed: false, reason: .fixedMode)
        }

        if windowTransientErrors >= 2 && currentTarget > 1 {
            let previous = currentTarget
            currentTarget = max(1, currentTarget / 2)
            windowTransientErrors = 0
            awaitingScaleValidation = false
            preScaleThroughput = nil
            preScaleTarget = nil
            cooldownUntil = max(cooldownUntil, now.addingTimeInterval(4.0))
            lastEvaluationAt = now
            return EvaluationOutcome(
                targetConnections: currentTarget,
                changed: currentTarget != previous,
                reason: .errorDecrease
            )
        }

        return EvaluationOutcome(targetConnections: currentTarget, changed: false, reason: .unchanged)
    }

    /// Evaluates aggregate throughput and remaining work to decide whether to hold, step up, or step back.
    public func evaluate(
        instantThroughputBytesPerSec: Double,
        activeWorkers: Int,
        remainingBytes: Int64,
        minSplitSize: Int64,
        now: Date = Date()
    ) -> EvaluationOutcome {
        lock.lock()
        defer { lock.unlock() }

        if instantThroughputBytesPerSec > 0 {
            if ewmaThroughput <= 0 {
                ewmaThroughput = instantThroughputBytesPerSec
            } else {
                ewmaThroughput = 0.45 * instantThroughputBytesPerSec + 0.55 * ewmaThroughput
            }
        }

        guard isAdaptive else {
            return EvaluationOutcome(targetConnections: currentTarget, changed: false, reason: .fixedMode)
        }

        guard now.timeIntervalSince(lastEvaluationAt) >= evaluationInterval else {
            return EvaluationOutcome(targetConnections: currentTarget, changed: false, reason: .unchanged)
        }
        lastEvaluationAt = now

        defer {
            windowTransientErrors = 0
            windowRateLimits = 0
        }

        if now < cooldownUntil {
            return EvaluationOutcome(targetConnections: currentTarget, changed: false, reason: .cooldown)
        }

        if remainingBytes < minSplitSize * 2 {
            return EvaluationOutcome(targetConnections: currentTarget, changed: false, reason: .nearCompletionHold)
        }

        if windowRateLimits > 0 {
            return EvaluationOutcome(targetConnections: currentTarget, changed: false, reason: .cooldown)
        }

        // Validate whether a prior scale-up actually improved aggregate throughput.
        if awaitingScaleValidation, let baseline = preScaleThroughput, let priorTarget = preScaleTarget {
            awaitingScaleValidation = false
            preScaleThroughput = nil
            preScaleTarget = nil

            let gainRatio = baseline > 0 ? (ewmaThroughput - baseline) / baseline : 0

            if gainRatio < -0.10 && currentTarget > priorTarget {
                // Adding connections hurt throughput (contention / server throttling); step back cleanly.
                currentTarget = max(1, priorTarget)
                cooldownUntil = now.addingTimeInterval(6.0)
                return EvaluationOutcome(
                    targetConnections: currentTarget,
                    changed: true,
                    reason: .throughputDegradedStepBack
                )
            } else if gainRatio < 0.08 {
                // Bandwidth is likely saturated; hold current concurrency and pause further probing.
                cooldownUntil = now.addingTimeInterval(8.0)
                return EvaluationOutcome(
                    targetConnections: currentTarget,
                    changed: false,
                    reason: .plateauHold
                )
            }
        }

        // Only consider scaling up if current workers are utilized and we have headroom below maxConnections.
        if currentTarget < maxConnections && activeWorkers >= currentTarget && ewmaThroughput > 0 {
            let previous = currentTarget
            let step = currentTarget < 8 ? max(2, currentTarget) : max(2, min(4, currentTarget / 2))
            let nextTarget = min(maxConnections, currentTarget + step)
            if nextTarget > previous {
                preScaleThroughput = ewmaThroughput
                preScaleTarget = previous
                awaitingScaleValidation = true
                currentTarget = nextTarget
                return EvaluationOutcome(
                    targetConnections: currentTarget,
                    changed: true,
                    reason: .throughputGainScaleUp
                )
            }
        }

        return EvaluationOutcome(targetConnections: currentTarget, changed: false, reason: .unchanged)
    }
}
