import Foundation
import OvertoneCore

struct ProbedTags: Codable, Sendable, Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var replayGain: TrackLoudness.ReplayGainTags?

    mutating func set(_ key: String, _ value: String?) {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)),
              !value.isEmpty else { return }
        switch key {
        case "TITLE": if title == nil { title = value }
        case "ARTIST": if artist == nil { artist = value }
        case "ALBUM": if album == nil { album = value }
        default:
            if key.hasPrefix("REPLAYGAIN_") {
                let previous = replayGain ?? TrackLoudness.ReplayGainTags()
                var values = previous
                values.set(key, value)
                if values != previous { replayGain = values }
            }
        }
    }

    func overlay(_ path: TrackSnapshot) -> TrackSnapshot {
        TrackSnapshot(title: title ?? path.title, artists: artist.map { [$0] } ?? path.artists,
                      album: album ?? path.album, duration: path.duration)
    }
}

enum TagProbeIssue: Error {
    case budget, unsupportedFlags, noRange, malformed, unknownFormat
}

struct RemoteTagProbe {
    private var input: Input
    private var tags = ProbedTags()
    private var incomplete = false

    static func read(revision: String, budget: ProbeBudget = ProbeBudget(),
                     fetch: @escaping @Sendable (Range<Int64>, Int64?) async throws -> RangeResponse) async throws -> MetadataProbeResult {
        var probe = Self(input: Input(bytes: budget.maxPayloadBytes, requests: budget.maxRequests,
                                     windowSize: max(4_096, budget.maxPayloadBytes / max(1, budget.maxRequests)),
                                     fetch: fetch))
        let completeness: MetadataProbeResult.Completeness
        let reason: MetadataProbeResult.Reason?
        do {
            try await probe.parse()
            completeness = probe.incomplete ? .partial : .complete
            reason = probe.incomplete ? .unsupportedFlags : nil
        } catch let error as TagProbeIssue {
            switch error {
            case .budget: (completeness, reason) = (.partial, .budget)
            case .unsupportedFlags: (completeness, reason) = (probe.tags == ProbedTags() ? .unsupported : .partial, .unsupportedFlags)
            case .noRange: (completeness, reason) = (.unsupported, .noRange)
            case .malformed: (completeness, reason) = (.partial, .malformed)
            case .unknownFormat: (completeness, reason) = (.unsupported, nil)
            }
        }
        return MetadataProbeResult(verifiedFieldsJSON: try JSONEncoder().encode(probe.tags),
            contentRevision: revision, completeness: completeness, reason: reason, payloadBudget: budget.maxPayloadBytes)
    }

    static func readAvailable(_ response: RangeResponse, revision: String) async throws -> MetadataProbeResult {
        let result = try await read(revision: revision) { range, _ in
            guard range.lowerBound < response.data.count else { throw TagProbeIssue.budget }
            let end = min(range.upperBound, Int64(response.data.count))
            return RangeResponse(data: response.data.subdata(in: Int(range.lowerBound)..<Int(end)),
                                 total: response.total, etag: response.etag)
        }
        return MetadataProbeResult(verifiedFieldsJSON: result.verifiedFieldsJSON, contentRevision: revision,
                                   completeness: result.completeness, reason: result.reason, payloadBudget: 0)
    }

    private mutating func parse() async throws {
        let header = try await input.read(0, 10, limit: .max)
        if header.starts(with: Data("fLaC".utf8)) {
            try await flac()
        } else if header.starts(with: Data("ID3".utf8)) {
            try await id3(header)
        } else if header.code(4) == "ftyp" {
            try await mp4(0, end: input.length, parent: .root)
        } else {
            throw TagProbeIssue.unknownFormat
        }
    }

    private mutating func flac() async throws {
        var position: Int64 = 4
        while true {
            let header = try await input.read(position, 4, limit: input.length)
            let start = position + 4
            let end = try Input.end(start, count: header.number(1, 3), limit: input.length)
            if header[0] & 127 == 4 { try await comments(start, end: end) }
            if header[0] & 128 != 0 { return }
            position = end
        }
    }

    private mutating func comments(_ start: Int64, end: Int64) async throws {
        let vendor = try await input.read(start, 4, limit: end)
        var position = try Input.end(start + 4, count: vendor.number(0, 4, littleEndian: true), limit: end)
        let header = try await input.read(position, 4, limit: end)
        let count = header.number(0, 4, littleEndian: true)
        position += 4
        guard count <= UInt64((end - position) / 4) else { throw TagProbeIssue.malformed }
        for _ in 0..<count {
            let size = try await input.read(position, 4, limit: end).number(0, 4, littleEndian: true)
            let start = position + 4
            position = try Input.end(start, count: size, limit: end)
            if size > 16_384 { incomplete = true; continue }
            let field = try await input.read(start, Int(size), limit: end)
            guard let pair = String(data: field, encoding: .utf8)?.split(separator: "=", maxSplits: 1),
                  pair.count == 2 else { incomplete = true; continue }
            tags.set(pair[0].uppercased(), String(pair[1]))
        }
    }

    private mutating func id3(_ header: Data) async throws {
        let version = header[3]
        guard [3, 4].contains(version), header[5] == 0 else { throw TagProbeIssue.unsupportedFlags }
        let end = try Input.end(10, count: header.synchsafe(6), limit: input.length)
        var position: Int64 = 10
        while end - position >= 10 {
            let frame = try await input.read(position, 10, limit: end)
            if frame[0] == 0 { return }
            let size = try version == 4 ? frame.synchsafe(4) : frame.number(4, 4)
            let start = position + 10
            position = try Input.end(start, count: size, limit: end)
            guard let key = Self.id3Fields[frame.code(0)], size > 0 else { continue }
            guard frame[9] == 0, size <= 16_384 else { incomplete = true; continue }
            let data = try await input.read(start, Int(size), limit: end)
            let encoding: String.Encoding
            switch data[0] {
            case 0: encoding = .isoLatin1
            case 1: encoding = .utf16
            case 2 where version == 4: encoding = .utf16BigEndian
            case 3 where version == 4: encoding = .utf8
            default: incomplete = true; continue
            }
            let value = String(data: data.dropFirst(), encoding: encoding)
            if value == nil { incomplete = true }
            tags.set(key, value?.split(separator: "\0").first.map(String.init))
        }
    }

    private static let id3Fields = ["TIT2": "TITLE", "TPE1": "ARTIST", "TALB": "ALBUM"]
    private static let mp4Fields = ["©nam": "TITLE", "©ART": "ARTIST", "©alb": "ALBUM"]
    private enum BoxParent {
        case root, moov, udta, meta, ilst, item(String)
    }

    private mutating func mp4(_ start: Int64, end: Int64, parent: BoxParent) async throws {
        var position = start
        while position < end {
            let header = try await input.read(position, 8, limit: end)
            let code = header.code(4)
            let size = header.number(0, 4)
            let headerLength: Int64 = size == 1 ? 16 : 8
            let length: UInt64
            switch size {
            case 0: length = UInt64(end - position)
            case 1: length = try await input.read(position + 8, 8, limit: end).number(0, 8)
            default: length = size
            }
            guard length >= headerLength else { throw TagProbeIssue.malformed }
            let boxEnd = try Input.end(position, count: length, limit: end)
            let body = position + headerLength

            switch (parent, code) {
            case (.root, "moov"): try await mp4(body, end: boxEnd, parent: .moov)
            case (.moov, "udta"): try await mp4(body, end: boxEnd, parent: .udta)
            case (.moov, "meta"), (.udta, "meta"):
                let version = try await input.read(body, 4, limit: boxEnd)
                if version.number(0, 4) == 0 { try await mp4(body + 4, end: boxEnd, parent: .meta) }
                else { incomplete = true }
            case (.meta, "ilst"): try await mp4(body, end: boxEnd, parent: .ilst)
            case (.ilst, _):
                if let key = Self.mp4Fields[code] { try await mp4(body, end: boxEnd, parent: .item(key)) }
            case let (.item(key), "data"):
                let descriptor = try await input.read(body, 8, limit: boxEnd)
                let count = boxEnd - body - 8
                guard descriptor.number(0, 4) == 1, count <= 16_384 else {
                    incomplete = true
                    position = boxEnd
                    continue
                }
                let bytes = try await input.read(body + 8, Int(count), limit: boxEnd)
                let value = String(data: bytes, encoding: .utf8)
                if value == nil { incomplete = true }
                tags.set(key, value)
            default: break
            }
            position = boxEnd
        }
    }

    private struct Input {
        var bytes: Int
        var requests: Int
        let windowSize: Int
        let fetch: @Sendable (Range<Int64>, Int64?) async throws -> RangeResponse
        var length: Int64 = .max
        var window: Range<Int64> = 0..<0
        var data = Data()

        mutating func read(_ offset: Int64, _ count: Int, limit: Int64) async throws -> Data {
            let end = try Self.end(offset, count: UInt64(count), limit: min(limit, length))
            if count == 0 { return Data() }
            try Task.checkCancellation()
            if offset < window.lowerBound || end > window.upperBound {
                guard requests > 0, bytes >= count else { throw TagProbeIssue.budget }
                let readAhead = window.isEmpty ? 4_096 : windowSize
                let size = min(Int64(max(count, readAhead)), Int64(bytes), length - offset)
                requests -= 1
                bytes -= Int(size)
                let response = try await fetch(offset..<(offset + size), length == .max ? nil : length)
                length = response.total
                data = response.data
                window = offset..<(offset + Int64(data.count))
                guard end <= length else { throw TagProbeIssue.malformed }
                guard end <= window.upperBound else { throw TagProbeIssue.budget }
            }
            return data.subdata(in: Int(offset - window.lowerBound)..<Int(end - window.lowerBound))
        }

        static func end(_ offset: Int64, count: UInt64, limit: Int64) throws -> Int64 {
            guard offset >= 0, offset <= limit, count <= UInt64(limit - offset) else { throw TagProbeIssue.malformed }
            return offset + Int64(count)
        }
    }
}

private extension Data {
    func number(_ offset: Int, _ count: Int, littleEndian: Bool = false) -> UInt64 {
        (0..<count).reduce(0) { result, index in
            (result << 8) | UInt64(self[offset + (littleEndian ? count - index - 1 : index)])
        }
    }

    func code(_ offset: Int) -> String {
        String(String.UnicodeScalarView(self[offset..<(offset + 4)].map { Unicode.Scalar($0) }))
    }

    func synchsafe(_ offset: Int) throws -> UInt64 {
        try self[offset..<(offset + 4)].reduce(0) { result, byte in
            guard byte < 128 else { throw TagProbeIssue.malformed }
            return (result << 7) | UInt64(byte)
        }
    }
}
