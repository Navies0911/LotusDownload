import XCTest
@testable import LotusDownloadEngine

final class SegmentSchedulerTests: XCTestCase {

    func testInitialPartitioningCoversFullRangeWithoutOverlapOrGap() {
        let total: Int64 = 100 * 1024 * 1024 + 137 // non-aligned total size
        let scheduler = SegmentScheduler(
            totalBytes: total,
            supportsRange: true,
            initialConcurrency: 8,
            minSegmentSize: 1 * 1024 * 1024
        )

        let segs = scheduler.snapshots()
        XCTAssertEqual(segs.count, 8)
        XCTAssertEqual(segs.first?.startOffset, 0)
        XCTAssertEqual(segs.last?.endOffset, total - 1)

        var expectedStart: Int64 = 0
        for seg in segs {
            XCTAssertEqual(seg.startOffset, expectedStart)
            XCTAssertGreaterThanOrEqual(seg.endOffset, seg.startOffset)
            expectedStart = seg.endOffset + 1
        }
        XCTAssertEqual(expectedStart, total)
    }

    func testDynamicWorkStealingSplitsSlowActiveSegment() {
        let total: Int64 = 20 * 1024 * 1024
        let scheduler = SegmentScheduler(
            totalBytes: total,
            supportsRange: true,
            initialConcurrency: 2,
            minSegmentSize: 1 * 1024 * 1024
        )

        guard let seg0 = scheduler.claimNextSegment(minSplitSize: 1 * 1024 * 1024),
              let seg1 = scheduler.claimNextSegment(minSplitSize: 1 * 1024 * 1024) else {
            return XCTFail("Expected two initial segments")
        }

        // seg0 progresses fast (9 MB/s), seg1 is slow (100 KB/s)
        scheduler.recordProgress(segmentID: seg0.id, addedBytes: 6 * 1024 * 1024, speedBytesPerSecond: 9_000_000)
        scheduler.recordProgress(segmentID: seg1.id, addedBytes: 512 * 1024, speedBytesPerSecond: 100_000)

        // Third worker asks for work -> should split slow seg1!
        guard let stolen = scheduler.claimNextSegment(minSplitSize: 1 * 1024 * 1024) else {
            return XCTFail("Expected work stealing to split slow active segment")
        }

        let updatedSeg1End = scheduler.currentEndOffset(for: seg1.id)!
        XCTAssertEqual(updatedSeg1End + 1, stolen.startOffset)
        XCTAssertEqual(stolen.endOffset, total - 1)
        XCTAssertGreaterThan(stolen.totalBytes ?? 0, 1 * 1024 * 1024)
        XCTAssertEqual(stolen.startOffset % 4096, 0)

        // Verify total coverage across all 3 segments equals exact `total`
        let sum = scheduler.snapshots().reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }
        XCTAssertEqual(sum, total)
    }

    func testRestoreFromPersistedResetsInterruptedSegments() {
        let persisted = [
            SegmentSnapshot(index: 0, startOffset: 0, endOffset: 999, downloadedBytes: 1000, state: .completed),
            SegmentSnapshot(index: 1, startOffset: 1000, endOffset: 1999, downloadedBytes: 400, state: .active),
            SegmentSnapshot(index: 2, startOffset: 2000, endOffset: 2999, downloadedBytes: 0, state: .failed)
        ]

        let scheduler = SegmentScheduler(
            totalBytes: 3000,
            supportsRange: true,
            initialConcurrency: 4,
            minSegmentSize: 1024,
            existingSegments: persisted
        )

        let restored = scheduler.snapshots()
        XCTAssertEqual(restored[0].state, .completed)
        XCTAssertEqual(restored[1].state, .pending)
        XCTAssertEqual(restored[1].currentOffset, 1400)
        XCTAssertEqual(restored[2].state, .pending)
        XCTAssertEqual(restored[2].currentOffset, 2000)
    }
}
