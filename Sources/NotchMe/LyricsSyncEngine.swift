import Foundation

enum LyricsSyncEngine {
    /// Returns the last line at or before elapsed + offset in O(log n).
    static func activeIndex(lines: [LyricLine], elapsed: TimeInterval, timeOffset: TimeInterval = 0) -> Int? {
        guard !lines.isEmpty else { return nil }
        let target = max(0, elapsed + timeOffset)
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
