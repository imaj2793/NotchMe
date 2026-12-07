import SwiftUI

struct SyncedLyricsView: View {
    let lines: [LyricLine]
    let position: TimeInterval
    let observedAt: Date
    let isPlaying: Bool
    let isSynced: Bool
    let timeOffset: TimeInterval
    var compact = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.05, paused: !isPlaying || !isSynced)) { context in
            let elapsed = isPlaying ? position + max(0, context.date.timeIntervalSince(observedAt)) : position
            let active: Int? = {
                if isSynced {
                    if let idx = LyricsSyncEngine.activeIndex(lines: lines, elapsed: elapsed, timeOffset: timeOffset) {
                        return idx
                    }
                    // Before the first timestamp, show the first lyric line instead of a blank view.
                    return lines.isEmpty ? nil : 0
                }
                return lines.isEmpty ? nil : min(1, lines.count - 1)
            }()
            VStack(spacing: compact ? 3 : 7) {
                lyricText(at: active.map { $0 - 1 }, size: compact ? 9 : 10, opacity: 0.38)
                lyricText(at: active, size: compact ? 13 : 14, opacity: 1)
                    .id(active.flatMap { lines.indices.contains($0) ? lines[$0].id : nil })
                    .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity),
                                            removal: .move(edge: .top).combined(with: .opacity)))
                lyricText(at: active.map { $0 + 1 }, size: compact ? 9 : 10, opacity: 0.38)
            }
            .frame(maxWidth: .infinity, minHeight: compact ? 68 : 132, maxHeight: compact ? 68 : 132)
            .animation(.spring(response: 0.38, dampingFraction: 0.82), value: active)
        }
    }

    @ViewBuilder
    private func lyricText(at index: Int?, size: CGFloat, opacity: Double) -> some View {
        if let index, lines.indices.contains(index) {
            Text(lines[index].text)
                .font(.system(size: size, weight: size > 12 ? .semibold : .medium))
                .foregroundStyle(.white.opacity(opacity))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(maxWidth: .infinity)
        } else {
            Text(" ")
                .font(.system(size: size))
                .frame(maxWidth: .infinity)
        }
    }
}
