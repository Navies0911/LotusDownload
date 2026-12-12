import XCTest
@testable import LotusDownloadEngine

final class AdaptiveConcurrencyTests: XCTestCase {

    func testFixedModeNeverChangesTarget() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let ctrl = AdaptiveConcurrencyController(maxConnections: 16, isAdaptive: false, evaluationInterval: 1.0, now: t0)
        XCTAssertEqual(ctrl.targetConnections, 16)

        let rateRes = ctrl.recordRateLimit(retryAfterSeconds: 2, now: t0.addingTimeInterval(1))
        XCTAssertEqual(rateRes.targetConnections, 16)
        XCTAssertFalse(rateRes.changed)

        let eval = ctrl.evaluate(
            instantThroughputBytesPerSec: 10_000_000,
            activeWorkers: 16,
            remainingBytes: 100_000_000,
            minSplitSize: 1_048_576,
            now: t0.addingTimeInterval(3)
        )
        XCTAssertEqual(eval.targetConnections, 16)
        XCTAssertEqual(eval.reason, .fixedMode)
    }

    func testAdaptiveScalesUpOnThroughputGainAndStepsBackOnDegradation() {
        let t0 = Date(timeIntervalSince1970: 2000)
        let ctrl = AdaptiveConcurrencyController(
            maxConnections: 16,
            isAdaptive: true,
            initialFileSize: 500_000_000,
            evaluationInterval: 1.0,
            now: t0
        )
        XCTAssertEqual(ctrl.targetConnections, 4)

        // First evaluation: healthy throughput at 4 workers -> slow-start scales up to 8
        let step1 = ctrl.evaluate(
            instantThroughputBytesPerSec: 20_000_000,
            activeWorkers: 4,
            remainingBytes: 400_000_000,
            minSplitSize: 1_048_576,
            now: t0.addingTimeInterval(1.5)
        )
        XCTAssertTrue(step1.changed)
        XCTAssertEqual(step1.targetConnections, 8)
        XCTAssertEqual(step1.reason, .throughputGainScaleUp)

        // Next evaluation: throughput jumps +40% -> scales up further
        let step2 = ctrl.evaluate(
            instantThroughputBytesPerSec: 36_000_000,
            activeWorkers: 8,
            remainingBytes: 350_000_000,
            minSplitSize: 1_048_576,
            now: t0.addingTimeInterval(3.0)
        )
        XCTAssertTrue(step2.changed)
        XCTAssertGreaterThan(step2.targetConnections, 8)
        let prevBeforeDrop = step2.targetConnections

        // Next evaluation: server congestion drops throughput sharply -> steps back!
        let step3 = ctrl.evaluate(
            instantThroughputBytesPerSec: 10_000_000,
            activeWorkers: prevBeforeDrop,
            remainingBytes: 300_000_000,
            minSplitSize: 1_048_576,
            now: t0.addingTimeInterval(4.5)
        )
        XCTAssertTrue(step3.changed)
        XCTAssertLessThan(step3.targetConnections, prevBeforeDrop)
        XCTAssertEqual(step3.reason, .throughputDegradedStepBack)
    }

    func testRateLimitMultiplicativeDecreaseAndCooldown() {
        let t0 = Date(timeIntervalSince1970: 3000)
        let ctrl = AdaptiveConcurrencyController(
            maxConnections: 16,
            isAdaptive: true,
            initialFileSize: 500_000_000,
            evaluationInterval: 1.0,
            now: t0
        )
        // Starts at 4; 429 cuts in half -> 2
        let dec = ctrl.recordRateLimit(retryAfterSeconds: 3.0, now: t0.addingTimeInterval(1.0))
        XCTAssertTrue(dec.changed)
        XCTAssertEqual(dec.targetConnections, 2)
        XCTAssertEqual(dec.reason, .throttleDecrease)

        // During cooldown window, must NOT scale back up
        let duringCooldown = ctrl.evaluate(
            instantThroughputBytesPerSec: 50_000_000,
            activeWorkers: 2,
            remainingBytes: 400_000_000,
            minSplitSize: 1_048_576,
            now: t0.addingTimeInterval(3.0)
        )
        XCTAssertFalse(duringCooldown.changed)
        XCTAssertEqual(duringCooldown.targetConnections, 2)
        XCTAssertEqual(duringCooldown.reason, .cooldown)
    }
}
