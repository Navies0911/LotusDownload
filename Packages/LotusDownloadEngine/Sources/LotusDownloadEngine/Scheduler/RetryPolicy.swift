import Foundation

/// Retry decision produced by `RetryPolicy`.
public struct RetryDecision: Sendable, Equatable {
    public let shouldRetry: Bool
    public let delaySeconds: TimeInterval
    public let isRateLimitOrOverload: Bool

    public init(shouldRetry: Bool, delaySeconds: TimeInterval, isRateLimitOrOverload: Bool) {
        self.shouldRetry = shouldRetry
        self.delaySeconds = delaySeconds
        self.isRateLimitOrOverload = isRateLimitOrOverload
    }

    public static let doNotRetry = RetryDecision(shouldRetry: false, delaySeconds: 0, isRateLimitOrOverload: false)
}

/// Exponential backoff with jitter and RFC 9110 `Retry-After` compliance.
public struct RetryPolicy: Sendable {
    public let maxAttempts: Int
    public let baseDelaySeconds: TimeInterval
    public let maxDelaySeconds: TimeInterval
    public let maxRetryAfterSeconds: TimeInterval

    public init(
        maxAttempts: Int = 8,
        baseDelaySeconds: TimeInterval = 0.5,
        maxDelaySeconds: TimeInterval = 30.0,
        maxRetryAfterSeconds: TimeInterval = 120.0
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.baseDelaySeconds = max(0.05, baseDelaySeconds)
        self.maxDelaySeconds = max(baseDelaySeconds, maxDelaySeconds)
        self.maxRetryAfterSeconds = max(maxDelaySeconds, maxRetryAfterSeconds)
    }

    public func evaluate(error: DownloadError, attempt: Int) -> RetryDecision {
        guard attempt <= maxAttempts else {
            return .doNotRetry
        }

        switch error {
        case .cancelled,
             .invalidURL,
             .insufficientDiskSpace,
             .checksumMismatch,
             .remoteFileChanged,
             .rangeNotSatisfiable,
             .invalidContentRange,
             .wifiOnlyPolicyBlocked,
             .cellularBlocked:
            return .doNotRetry

        case .httpStatusError(let statusCode, let retryAfter, _):
            if statusCode == 429 || statusCode == 503 {
                let expDelay = exponentialDelay(attempt: attempt)
                let honored = retryAfter.map { min(maxRetryAfterSeconds, max(0.1, $0)) } ?? 0
                return RetryDecision(
                    shouldRetry: true,
                    delaySeconds: max(expDelay, honored),
                    isRateLimitOrOverload: true
                )
            }
            if statusCode == 408 || statusCode == 500 || statusCode == 502 || statusCode == 504 {
                return RetryDecision(
                    shouldRetry: true,
                    delaySeconds: exponentialDelay(attempt: attempt),
                    isRateLimitOrOverload: statusCode >= 500
                )
            }
            // 400, 401, 403, 404, 410, etc. are terminal client errors.
            return .doNotRetry

        case .networkUnavailable, .timeout, .unknown:
            return RetryDecision(
                shouldRetry: true,
                delaySeconds: exponentialDelay(attempt: attempt),
                isRateLimitOrOverload: false
            )

        case .fileSystemError:
            return .doNotRetry
        }
    }

    private func exponentialDelay(attempt: Int) -> TimeInterval {
        let exponent = max(0, min(10, attempt - 1))
        let raw = min(maxDelaySeconds, baseDelaySeconds * pow(2.0, Double(exponent)))
        // Add ±20% jitter to avoid thundering-herd retries across concurrent workers.
        let jitter = Double.random(in: 0.8...1.2)
        return max(0.05, raw * jitter)
    }
}
