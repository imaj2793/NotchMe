import Foundation

enum LRCParser {
    private static let timestampPattern = #"\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]"#

    static func parseSynced(_ source: String) -> [LyricLine] {
        guard let expression = try? NSRegularExpression(pattern: timestampPattern) else { return [] }
        var lines: [LyricLine] = []
        for rawLine in source.components(separatedBy: .newlines) {
            let nsLine = rawLine as NSString
            let matches = expression.matches(in: rawLine, range: NSRange(location: 0, length: nsLine.length))
            guard let last = matches.last else { continue }
            let text = nsLine.substring(from: last.range.location + last.range.length)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            for match in matches {
                guard let minuteRange = Range(match.range(at: 1), in: rawLine),
                      let secondRange = Range(match.range(at: 2), in: rawLine) else { continue }
                let minutes = Double(rawLine[minuteRange]) ?? 0
                let seconds = Double(rawLine[secondRange]) ?? 0
                let fraction: Double
                if let fractionRange = Range(match.range(at: 3), in: rawLine) {
                    let digits = String(rawLine[fractionRange])
                    fraction = (Double(digits) ?? 0) / pow(10, Double(digits.count))
                } else {
                    fraction = 0
                }
                lines.append(LyricLine(time: minutes * 60 + seconds + fraction, text: text))
            }
        }
        return lines.sorted { $0.time < $1.time }
    }

    static func parsePlain(_ source: String) -> [LyricLine] {
        source.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { LyricLine(time: 0, text: $0) }
    }
}
