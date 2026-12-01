import Foundation
import OvertoneCore

actor LyricsService {
    enum LookupError: LocalizedError {
        case unavailable, retryLater

        var errorDescription: String? {
            switch self {
            case .unavailable: "Lyrics lookup is unavailable."
            case .retryLater: "The lyrics service is busy. Try again later."
            }
        }
    }

    private struct Reply: Decodable {
        let trackName: String
        let artistName: String
        let albumName: String
        let duration: Double
        let instrumental: Bool
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    private let session: URLSession
    private let clock = ContinuousClock()
    private var nextRequest: ContinuousClock.Instant?

    init(session: URLSession = HTTPPolicy.session()) {
        self.session = session
    }

    deinit { session.invalidateAndCancel() }

    static func canLookup(_ track: TrackSnapshot) -> Bool {
        track.artists.first?.isEmpty == false && track.album?.isEmpty == false
            && (track.duration.map { $0.isFinite && $0 > 0 } ?? false)
    }

    func lookup(_ track: TrackSnapshot) async throws -> TrackLyrics {
        guard Self.canLookup(track), let artist = track.artists.first, let album = track.album,
              let duration = track.duration else { return .notFound }
        while let nextRequest, nextRequest > clock.now {
            // Long Retry-After values are kept for the next explicit user request.
            if clock.now.duration(to: nextRequest) > .seconds(2) { throw LookupError.retryLater }
            try await clock.sleep(until: nextRequest)
        }
        try Task.checkCancellation()
        nextRequest = clock.now + .seconds(1)

        let endpoint = URL(string: "https://lrclib.net/api/get")!
        var request = URLRequest(url: endpoint.appending(queryItems: [
            URLQueryItem(name: "track_name", value: track.title),
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "album_name", value: album),
            URLQueryItem(name: "duration", value: String(duration))
        ]))
        request.setValue("Overtone/1.0 (tech.hyperseek.overtone)", forHTTPHeaderField: "User-Agent")
        let (body, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { body.task.cancel(); throw LookupError.unavailable }
        if [429, 503].contains(http.statusCode) {
            body.task.cancel()
            let delay = HTTPPolicy.retryAfter(http.value(forHTTPHeaderField: "Retry-After"), default: 15)
            nextRequest = clock.now + .seconds(delay)
            throw LookupError.retryLater
        }
        if http.statusCode == 404 { body.task.cancel(); return .notFound }
        guard http.statusCode == 200 else { body.task.cancel(); throw LookupError.unavailable }

        let data = try await HTTPPolicy.collect(body, limit: 512 * 1_024)
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard abs(reply.duration - duration) <= 2, Self.same(reply.trackName, track.title),
              Self.same(reply.artistName, artist), Self.same(reply.albumName, album)
        else { return .notFound }
        if reply.instrumental { return .instrumental }
        if let synced = reply.syncedLyrics, case let .synchronized(lines) = TrackLyrics.parse(synced),
           lines.last.map({ $0.time <= duration + 2 }) == true { return .synchronized(lines) }
        if let plain = reply.plainLyrics, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .plain(plain)
        }
        return .notFound
    }

    private static func same(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
            == rhs.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
    }
}
