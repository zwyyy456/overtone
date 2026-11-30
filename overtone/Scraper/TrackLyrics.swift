import Foundation

enum TrackLyrics: Codable, Sendable, Equatable {
    struct Line: Codable, Sendable, Equatable {
        let time: Double
        let text: String
    }

    case synchronized([Line])
    case plain(String)
    case instrumental
    case notFound

    static func parse(_ input: String) -> TrackLyrics {
        var lines: [Line] = []
        var plain: [String] = []
        var offset: Double = 0
        for row in input.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var remaining = row[...]
            var times: [Double] = []
            while remaining.first == "[", let end = remaining.firstIndex(of: "]") {
                let tag = remaining[remaining.index(after: remaining.startIndex)..<end]
                if tag.lowercased().hasPrefix("offset:"), let milliseconds = Int(tag.dropFirst(7)) {
                    offset = Double(milliseconds) / 1_000
                } else if let time = timestamp(tag) {
                    times.append(time)
                } else if !isHeader(tag) {
                    break
                }
                remaining = remaining[remaining.index(after: end)...]
            }
            let text = remaining.trimmingCharacters(in: .whitespaces)
            if times.isEmpty {
                if !text.isEmpty || (row.isEmpty && !plain.isEmpty) { plain.append(text) }
            } else {
                lines.append(contentsOf: times.map { Line(time: $0, text: text) })
            }
        }
        if !lines.isEmpty {
            // A positive LRC offset advances the lyric relative to the audio.
            let adjusted = lines.map { Line(time: max(0, $0.time - offset), text: $0.text) }.sorted { $0.time < $1.time }
            return .synchronized(adjusted)
        }
        let text = plain.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? .notFound : .plain(text)
    }

    private static func isHeader(_ tag: Substring) -> Bool {
        let prefix = tag.prefix(while: { $0 != ":" }).lowercased()
        return ["ar", "ti", "al", "au", "by", "length", "re", "ve"].contains(prefix)
    }

    private static func timestamp(_ tag: Substring) -> Double? {
        let parts = tag.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let minute = Int(parts[0]), minute >= 0,
              let second = Double(parts[1]), second >= 0, second < 60 else { return nil }
        return Double(minute) * 60 + second
    }
}
