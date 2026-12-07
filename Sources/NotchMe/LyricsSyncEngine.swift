import Foundation

enum LyricsSyncEngine {
    /// Returns the last line at or before elapsed + offset in O(log n).
    static func activeIndex(lines: [LyricLine], elapsed: TimeInterval, timeOffset: TimeInterval = 0) -> Int? {
        guard !lines.isEmpty else { return nil }
        // Clamp to the lyrics timeline bounds so an offset/position mismatch never hides lyrics.
        let lastTime = lines.last?.time ?? 0
        let target = min(max(0, elapsed + timeOffset), max(0, lastTime))
        var low = 0
        var high = lines.count
        while low < high {
            let middle = low + (high - low) / 2
            if lines[middle].time <= target {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low > 0 else { return nil }
        return low - 1
    }
}
