import Foundation
import OvertoneCore

actor CoverArtService {
    enum LookupError: LocalizedError {
        case busy

        var errorDescription: String? { "The cover lookup service is busy. Try again later." }
    }

    private struct SearchResult: Decodable {
        struct Recording: Decodable {
            struct Credit: Decodable {
                let name: String
                let joinphrase: String?
            }

            struct Release: Decodable {
                struct Group: Decodable {
                    let id: UUID
                }

                let title: String
                let releaseGroup: Group?
                enum CodingKeys: String, CodingKey { case title, releaseGroup = "release-group" }
            }

            let title: String
            let length: Int?
            let artistCredit: [Credit]
            let releases: [Release]?
            enum CodingKeys: String, CodingKey { case title, length, releases, artistCredit = "artist-credit" }
        }

        let count: Int
        let recordings: [Recording]
    }

    static let configured: CoverArtService? = {
        guard let contact = Bundle.main.object(forInfoDictionaryKey: "OvertoneMetadataContact") as? String,
              !contact.isEmpty, !contact.hasPrefix("$(") else { return nil }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        return CoverArtService(userAgent: "Overtone/\(version) (\(contact))")
    }()

    private let userAgent: String
    private let session: URLSession
    private let clock = ContinuousClock()
    private var nextSearch: ContinuousClock.Instant?
    private var retryAt: ContinuousClock.Instant?

    init(userAgent: String, session: URLSession = HTTPPolicy.session()) {
        self.userAgent = userAgent
        self.session = session
    }

    deinit { session.invalidateAndCancel() }

    static func canLookup(_ track: TrackSnapshot) -> Bool {
        !normalized(track.title).isEmpty && !normalized(track.artists.joined(separator: ", ")).isEmpty
            && track.album.map { !normalized($0).isEmpty } == true
    }

    func lookup(_ track: TrackSnapshot) async throws -> Data? {
        guard Self.canLookup(track), let album = track.album else { return nil }
        let artist = track.artists.joined(separator: ", ")
        while let nextSearch, nextSearch > clock.now { try await clock.sleep(until: nextSearch) }
        try Task.checkCancellation()
        try checkBackoff()
        nextSearch = clock.now + .seconds(1)

        let search = URL(string: "https://musicbrainz.org/ws/2/recording")!
        let query = "recording:\(Self.quoted(track.title)) AND artist:\(Self.quoted(artist)) AND release:\(Self.quoted(album))"
        let url = search.appending(queryItems: [URLQueryItem(name: "query", value: query),
                                                URLQueryItem(name: "fmt", value: "json"),
                                                URLQueryItem(name: "limit", value: "25")])
        guard let data = try await fetch(url, limit: 2 * 1_024 * 1_024, allowMissing: false) else {
            throw LibraryError.invalidResponse
        }
        let results = try JSONDecoder().decode(SearchResult.self, from: data)
        guard results.count <= results.recordings.count else { return nil }
        var groups: Set<UUID> = []
        for recording in results.recordings {
            let credited = recording.artistCredit.map { $0.name + ($0.joinphrase ?? "") }.joined()
            guard Self.normalized(recording.title) == Self.normalized(track.title),
                  Self.normalized(credited) == Self.normalized(artist) else { continue }
            if let duration = track.duration {
                guard let length = recording.length, abs(Double(length) / 1_000 - duration) <= 2 else { continue }
            }
            for release in recording.releases ?? [] where Self.normalized(release.title) == Self.normalized(album) {
                guard let group = release.releaseGroup else { return nil }
                groups.insert(group.id)
            }
        }
        guard groups.count == 1, let group = groups.first else { return nil }

        try checkBackoff()
        let cover = URL(string: "https://coverartarchive.org")!
            .appending(path: "release-group/\(group.uuidString.lowercased())/front")
        return try await fetch(cover, limit: 20 * 1_024 * 1_024, allowMissing: true)
    }

    private func fetch(_ url: URL, limit: Int, allowMissing: Bool) async throws -> Data? {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (body, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { body.task.cancel(); throw LibraryError.invalidResponse }
        switch http.statusCode {
        case 200: return try await HTTPPolicy.collect(body, limit: limit)
        case 404 where allowMissing:
            body.task.cancel()
            return nil
        case 429, 503:
            body.task.cancel()
            let seconds = HTTPPolicy.retryAfter(http.value(forHTTPHeaderField: "Retry-After"), default: 15)
            let resume = clock.now + .seconds(seconds)
            retryAt = max(retryAt ?? resume, resume)
            throw LookupError.busy
        default:
            body.task.cancel()
            throw LibraryError.invalidResponse
        }
    }

    private func checkBackoff() throws {
        if let retryAt, retryAt > clock.now { throw LookupError.busy }
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func quoted(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
