import Foundation

/// Manages byte-range segments, resume restoration, and dynamic slow-segment work stealing.
public final class SegmentScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var segments: [SegmentSnapshot]
    public let totalBytes: Int64?
    public let supportsRange: Bool
    private let alignmentBytes: Int64 = 4096

    public init(
        totalBytes: Int64?,
        supportsRange: Bool,
        initialConcurrency: Int,
        minSegmentSize: Int64,
        existingSegments: [SegmentSnapshot] = []
    ) {
        self.totalBytes = totalBytes
        self.supportsRange = supportsRange

        if !existingSegments.isEmpty {
            // Restore persisted segments, converting interrupted active/failed slices back to pending.
            self.segments = existingSegments.map { seg in
                var copy = seg
                if copy.state != .completed {
                    if let remaining = copy.remainingBytes, remaining <= 0 {
                        copy.state = .completed
                    } else {
                        copy.state = .pending
                        copy.currentSpeedBytesPerSecond = 0
                    }
                }
                return copy
            }
        } else {
            self.segments = Self.createInitialSegments(
                totalBytes: totalBytes,
                supportsRange: supportsRange,
                initialConcurrency: initialConcurrency,
                minSegmentSize: minSegmentSize
            )
        }
    }

    private static func createInitialSegments(
        totalBytes: Int64?,
        supportsRange: Bool,
        initialConcurrency: Int,
        minSegmentSize: Int64
    ) -> [SegmentSnapshot] {
        guard let totalBytes else {
            // Unknown total length: single unbounded stream segment.
            return [SegmentSnapshot(index: 0, startOffset: 0, endOffset: -1)]
        }

        if totalBytes == 0 {
            return []
        }

        guard supportsRange else {
            return [SegmentSnapshot(index: 0, startOffset: 0, endOffset: totalBytes - 1)]
        }

        let safeMin = max(16 * 1024, minSegmentSize)
        let maxBySize = max(1, Int(totalBytes / safeMin))
        let count = max(1, min(initialConcurrency, maxBySize))

        if count == 1 {
            return [SegmentSnapshot(index: 0, startOffset: 0, endOffset: totalBytes - 1)]
        }

        let rawChunk = totalBytes / Int64(count)
        let alignedChunk = max(4096, (rawChunk / 4096) * 4096)

        var result: [SegmentSnapshot] = []
        result.reserveCapacity(count)
        var cursor: Int64 = 0
        for idx in 0..<count {
            let start = cursor
            let end: Int64
            if idx == count - 1 {
                end = totalBytes - 1
            } else {
                end = min(totalBytes - 1, start + alignedChunk - 1)
            }
            if start <= end {
                result.append(SegmentSnapshot(index: idx, startOffset: start, endOffset: end))
                cursor = end + 1
            }
            if cursor >= totalBytes {
                break
            }
        }
        return result
    }

    public func snapshots() -> [SegmentSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return segments
    }

    public var totalDownloadedBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return segments.reduce(into: Int64(0)) { $0 += $1.downloadedBytes }
    }

    public var remainingBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        if let total = totalBytes {
            return max(0, total - segments.reduce(into: Int64(0)) { $0 += $1.downloadedBytes })
        }
        return 0
    }

    public var activeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return segments.filter { $0.state == .active }.count
    }

    public var isAllCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        if totalBytes == 0 {
            return true
        }
        guard !segments.isEmpty else { return false }
        let allDone = segments.allSatisfy { $0.state == .completed }
        guard allDone else { return false }
        if let total = totalBytes {
            let downloaded = segments.reduce(into: Int64(0)) { $0 += $1.downloadedBytes }
            return downloaded == total
        }
        return true
    }

    /// Acquires the next pending segment, or dynamically splits the slowest/largest active segment (work stealing).
    public func claimNextSegment(minSplitSize: Int64) -> SegmentSnapshot? {
        lock.lock()
        defer { lock.unlock() }

        // 1. Prefer existing pending segments first.
        if let pendingIdx = segments.firstIndex(where: { $0.state == .pending }) {
            segments[pendingIdx].state = .active
            segments[pendingIdx].lastError = nil
            return segments[pendingIdx]
        }

        // 2. Dynamic work-stealing & slow-segment load balancing when Range is supported.
        guard supportsRange else { return nil }
        let effectiveMinSplit = max(32 * 1024, minSplitSize)

        var bestVictimIndex: Int?
        var bestScore: Double = -1

        for idx in segments.indices {
            let seg = segments[idx]
            guard seg.state == .active,
                  let rem = seg.remainingBytes,
                  rem >= effectiveMinSplit * 2 else {
                continue
            }

            // Prefer segments with longest estimated remaining time; fall back to largest remaining span.
            let score: Double
            if seg.currentSpeedBytesPerSecond > 1024 {
                score = Double(rem) / seg.currentSpeedBytesPerSecond
            } else {
                // Unmeasured or stalled segment: prioritize splitting by remaining size.
                score = Double(rem) / 1024.0
            }

            if score > bestScore {
                bestScore = score
                bestVictimIndex = idx
            }
        }

        guard let victimIdx = bestVictimIndex else {
            return nil
        }

        let victim = segments[victimIdx]
        let victimCurrent = victim.currentOffset
        let victimRemaining = (victim.endOffset - victimCurrent) + 1
        guard victimRemaining >= effectiveMinSplit * 2 else {
            return nil
        }

        // Align split point to 4KB boundary while ensuring both halves have at least `effectiveMinSplit` bytes.
        let rawSplit = victimCurrent + (victimRemaining / 2)
        let alignedSplit = ((rawSplit + alignmentBytes - 1) / alignmentBytes) * alignmentBytes
        let minAllowedSplit = victimCurrent + effectiveMinSplit
        let maxAllowedSplit = victim.endOffset - effectiveMinSplit + 1
        guard minAllowedSplit <= maxAllowedSplit else {
            return nil
        }
        let splitOffset = min(maxAllowedSplit, max(minAllowedSplit, alignedSplit))
        guard splitOffset > victimCurrent && splitOffset <= victim.endOffset else {
            return nil
        }

        let stolenEnd = victim.endOffset
        segments[victimIdx].endOffset = splitOffset - 1

        let newSegment = SegmentSnapshot(
            index: segments.count,
            startOffset: splitOffset,
            endOffset: stolenEnd,
            downloadedBytes: 0,
            state: .active
        )
        segments.append(newSegment)
        return newSegment
    }

    /// Returns the live (possibly dynamically shrunk) `endOffset` for a running worker.
    public func currentEndOffset(for segmentID: UUID) -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return segments.first(where: { $0.id == segmentID })?.endOffset
    }

    /// Records bytes durably written for `segmentID`.
    public func recordProgress(segmentID: UUID, addedBytes: Int64, speedBytesPerSecond: Double) {
        guard addedBytes >= 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let idx = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        segments[idx].downloadedBytes += addedBytes
        if let total = segments[idx].totalBytes, segments[idx].downloadedBytes > total {
            segments[idx].downloadedBytes = total
        }
        segments[idx].currentSpeedBytesPerSecond = max(0, speedBytesPerSecond)
    }

    public func markCompleted(segmentID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        segments[idx].state = .completed
        segments[idx].currentSpeedBytesPerSecond = 0
        segments[idx].lastError = nil
    }

    public func requeuePending(segmentID: UUID, incrementRetry: Bool, errorDescription: String?) {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        if let rem = segments[idx].remainingBytes, rem <= 0 {
            segments[idx].state = .completed
            segments[idx].currentSpeedBytesPerSecond = 0
            return
        }
        segments[idx].state = .pending
        segments[idx].currentSpeedBytesPerSecond = 0
        if incrementRetry {
            segments[idx].retryCount += 1
        }
        segments[idx].lastError = errorDescription
    }

    public func markFailed(segmentID: UUID, errorDescription: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        segments[idx].state = .failed
        segments[idx].currentSpeedBytesPerSecond = 0
        segments[idx].lastError = errorDescription
    }
}
