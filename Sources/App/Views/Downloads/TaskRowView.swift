import SwiftUI
import LotusDownloadEngine

struct TaskRowView: View {
    @EnvironmentObject private var appState: AppState
    let task: DownloadTaskSnapshot

    var body: some View {
        let s = appState.strings
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: iconName(for: task.fileName))
                    .font(.title3)
                    .foregroundStyle(statusColor)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(task.fileName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if task.priority == .high {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }

                    HStack(spacing: 6) {
                        Text(s.statusLabel(task.status.rawValue))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(statusColor.opacity(0.15), in: Capsule())
                            .foregroundStyle(statusColor)

                        if task.status == .downloading {
                            Text("\(task.activeConnectionCount)x")
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(.secondary)
                        }

                        if let err = task.error, task.status == .failed || task.status == .waitingForNetwork {
                            Text(err.localizedDescription)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer()

                quickActionButton
            }

            if task.segments.count > 1 && task.status != .completed {
                SegmentMiniBar(segments: task.segments)
                    .frame(height: 6)
            } else {
                ProgressView(value: task.progress)
                    .tint(statusColor)
            }

            HStack {
                Text(sizeSummary)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer()

                if task.status == .downloading {
                    HStack(spacing: 8) {
                        Text(ByteFormatting.formatSpeed(task.currentSpeedBytesPerSecond))
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(Color.accentColor)
                        Text(ByteFormatting.formatETA(task.estimatedRemainingSeconds))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else if task.status == .completed {
                    if let avg = task.averageSpeedBytesPerSecond > 0 ? task.averageSpeedBytesPerSecond : nil {
                        Text(ByteFormatting.formatSpeed(avg))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var quickActionButton: some View {
        if task.status == .downloading || task.status == .probing || task.status == .queued || task.status == .backgroundDownloading {
            Button {
                appState.pause(taskID: task.id)
            } label: {
                Image(systemName: "pause.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.borderless)
        } else if task.status == .paused || task.status == .failed || task.status == .waitingForNetwork {
            Button {
                appState.resume(taskID: task.id)
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.borderless)
        } else if task.status == .completed {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
        }
    }

    private var sizeSummary: String {
        let downloaded = ByteFormatting.formatBytes(task.downloadedBytes)
        if let total = task.totalBytes, total >= 0 {
            let pct = Int((task.progress * 100).rounded())
            return "\(downloaded) / \(ByteFormatting.formatBytes(total)) (\(pct)%)"
        }
        return downloaded
    }

    private var statusColor: Color {
        switch task.status {
        case .downloading, .probing, .verifying:
            return .accentColor
        case .backgroundDownloading:
            return .indigo
        case .completed:
            return .green
        case .paused, .waitingForNetwork, .queued:
            return .orange
        case .failed, .cancelled:
            return .red
        }
    }

    private func iconName(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "zip", "rar", "7z", "tar", "gz", "xz", "bz2":
            return "doc.zipper"
        case "mp4", "mkv", "mov", "avi", "webm":
            return "film"
        case "mp3", "flac", "wav", "aac", "m4a":
            return "waveform"
        case "iso", "dmg", "img", "pkg", "ipa", "apk":
            return "opticaldisc"
        case "pdf", "epub":
            return "doc.richtext"
        case "png", "jpg", "jpeg", "heic", "webp":
            return "photo"
        default:
            return "doc.fill"
        }
    }
}

/// Compact multi-segment visual progress bar showing per-segment completion across the file span.
struct SegmentMiniBar: View {
    let segments: [SegmentSnapshot]

    var body: some View {
        GeometryReader { geo in
            let sorted = segments.sorted { $0.startOffset < $1.startOffset }
            let totalSpan = Double(max(1, sorted.reduce(Int64(0)) { $0 + ($1.totalBytes ?? 0) }))

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.16))

                HStack(spacing: 1) {
                    ForEach(sorted) { seg in
                        let segLen = Double(seg.totalBytes ?? 0)
                        let widthRatio = max(0.005, segLen / totalSpan)
                        let width = max(2, geo.size.width * widthRatio - 1)
                        ZStack(alignment: .leading) {
                            Rectangle()
                                .fill(Color.secondary.opacity(0.12))
                            Rectangle()
                                .fill(color(for: seg.state))
                                .frame(width: width * seg.progress)
                        }
                        .frame(width: width)
                    }
                }
                .clipShape(Capsule())
            }
        }
    }

    private func color(for state: SegmentState) -> Color {
        switch state {
        case .completed: return .green
        case .active: return .accentColor
        case .backgroundActive: return .indigo
        case .failed: return .red
        case .pending: return .orange.opacity(0.6)
        }
    }
}
