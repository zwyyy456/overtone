import Foundation
import OvertoneCore

actor PlexSource: MusicSourceProvider {
    let source: Source
    let resources: PlaybackResources
    private let session = HTTPPolicy.session()
    private var verifiedIdentity = false
    private var supportsMP3 = false

    init(source: Source, resources: PlaybackResources) {
        self.source = source
        self.resources = resources
    }

    deinit { session.invalidateAndCancel() }

    func capabilities(sourceID: UUID) async throws -> ProviderCapabilities {
        _ = try credential()
        try await verifyServer()
        return supportsMP3 ? [.randomAccessBytes, .originalDownload, .sequentialTranscode] : [.randomAccessBytes, .originalDownload]
    }

    func scanScopes() async throws -> [String] {
        let container = try await fetch("/library/sections", credential: credential())
        let sections = container.directory ?? []
        guard container.directory != nil || container.size == 0,
              (container.size ?? sections.count) == sections.count,
              (container.totalSize ?? sections.count) == sections.count,
              (container.offset ?? 0) == 0 else { throw LibraryError.invalidPage }
        return try sections.filter { $0.type == "artist" }.map { section in
            guard let id = Int(section.key), id > 0 else { throw LibraryError.invalidPage }
            return String(id)
        }
    }

    func scanPage(_ request: ScanRequest) async throws -> ScanPage {
        guard request.mode == .full, let section = Int(request.scopeKey), section > 0
        else { throw LibraryError.invalidPage }
        let offset: Int
        if let cursor = request.cursor {
            guard let value = Int(String(decoding: cursor, as: UTF8.self)), value > 0
            else { throw LibraryError.invalidPage }
            offset = value
        } else {
            offset = 0
        }
        let container = try await fetch("/library/sections/\(section)/all", query: [
            URLQueryItem(name: "type", value: "10"),
            URLQueryItem(name: "X-Plex-Container-Start", value: String(offset)),
            URLQueryItem(name: "X-Plex-Container-Size", value: String(request.limit))
        ], credential: credential())
        guard container.metadata != nil || container.size == 0,
              (container.offset ?? 0) == offset else { throw LibraryError.invalidPage }
        let tracks = container.metadata ?? []
        let (nextOffset, overflow) = offset.addingReportingOverflow(tracks.count)
        let total = container.totalSize ?? nextOffset
        guard !overflow, (container.size ?? tracks.count) == tracks.count,
              total >= nextOffset, !tracks.isEmpty || total == offset
        else { throw LibraryError.invalidPage }
        let items = try tracks.map { item in
            guard item.type == "track", let key = item.ratingKey, Int(key) != nil, let title = item.title
            else { throw LibraryError.invalidPage }
            let display = TrackSnapshot(title: title, artists: item.grandparentTitle.map { [$0] } ?? [],
                album: item.parentTitle, duration: item.duration.map { Double($0) / 1_000 })
            let part = item.media?.first?.parts.first
            let revision = Self.mediaRevision(partKey: part?.key, size: part?.size, updatedAt: item.updatedAt)
            return SourceTrackSnapshot(reference: SourceItemRef(sourceID: source.id, namespace: "ratingKey",
                remoteID: key), display: display, providerRevision: revision,
                metadataJSON: try JSONEncoder().encode(TrackMetadata(viewCount: item.viewCount, userRating: item.userRating,
                    updatedAt: item.updatedAt, plexRevision: revision, albumKey: item.parentRatingKey, artistKey: item.grandparentRatingKey)))
        }
        let more = nextOffset < total
        return ScanPage(items: items, explicitDeletions: [], nextCursor: more ? Data(String(nextOffset).utf8) : nil,
                        completion: more ? .morePages : .completeFullScope)
    }

    func resolve(_ reference: SourceItemRef, purpose: ResolvePurpose) async throws -> PlaybackPlan {
        guard reference.namespace == "ratingKey", Int(reference.remoteID) != nil
        else { throw PlaybackFailure.unsupportedRepresentation }
        let credential = try credential()
        let container = try await fetch("/library/metadata/\(reference.remoteID)", credential: credential)
        guard let item = container.metadata?.first, let part = item.media?.first?.parts.first,
              part.key.hasPrefix("/library/parts/") else { throw PlaybackFailure.unavailable(reference: reference) }
        let query = purpose == .explicitOfflineDownload ? [URLQueryItem(name: "download", value: "1")] : []
        let request = try request(part.key, query: query, credential: credential)
        if purpose == .playback, source.prefersPlexMP3, supportsMP3,
           let duration = item.duration, duration > 0 {
            let base = try self.request("/music/:/transcode/universal/", credential: credential)
            let transcode = PlexMP3(baseRequest: base, trackPath: "/library/metadata/\(reference.remoteID)")
            return await resources.register(.sequentialMP3(.init(duration: Double(duration) / 1_000, originalFallback: request) {
                try await transcode.open(at: $0)
            }), reference: reference)
        }
        return await resources.register(.remote(request), reference: reference)
    }

    static func mediaRevision(partKey: String?, size: Int64?, updatedAt: Int64?) -> String? {
        if let partKey, let components = URLComponents(string: partKey), components.scheme == nil, components.host == nil {
            let parts = components.path.split(separator: "/")
            if parts.count >= 4, parts[0] == "library", parts[1] == "parts", let id = Int64(parts[2]) {
                if parts.count == 5, let stamp = Int64(parts[3]) { return "part:\(id):\(stamp)" }
                return "part:\(id):size:\(size.map(String.init) ?? ""):updated:\(updatedAt.map(String.init) ?? "")"
            }
        }
        return updatedAt.map { "updated:\($0)" }
    }

    func waveform(for reference: SourceItemRef) async throws -> TrackWaveform? {
        guard reference.namespace == "ratingKey", Int(reference.remoteID) != nil else { return nil }
        let credential = try credential()
        let container = try await fetch("/library/metadata/\(reference.remoteID)", credential: credential)
        let streams = container.metadata?.first?.media?.first?.parts.first?.streams?.filter { $0.streamType == 2 && $0.id != nil } ?? []
        guard let id = (streams.first(where: { $0.selected == true }) ?? streams.first)?.id else { return nil }
        let request = try request("/library/streams/\(id)/levels",
            query: [URLQueryItem(name: "subsample", value: String(TrackWaveform.binCount))], credential: credential)
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 404 { bytes.task.cancel(); return nil }
        guard status == 200 else { bytes.task.cancel(); throw LibraryError.invalidResponse }
        let body = try await HTTPPolicy.collect(bytes, limit: 512 * 1_024)
        let levels = try JSONDecoder().decode(Levels.self, from: body).container.level.map(\.value)
        guard !levels.isEmpty else { return nil }
        let count = min(TrackWaveform.binCount, levels.count)
        let points = (0..<count).map { index in
            let slice = index * levels.count / count..<(index + 1) * levels.count / count
            return levels[slice].max() ?? -60
        }
        return TrackWaveform(kind: .loudnessDecibels, values: points)
    }

    func cover(for reference: SourceItemRef) async throws -> Data? {
        guard reference.namespace == "ratingKey", Int(reference.remoteID) != nil else { return nil }
        let credential = try credential()
        let container = try await fetch("/library/metadata/\(reference.remoteID)", credential: credential)
        guard let item = container.metadata?.first, let path = item.thumb ?? item.parentThumb,
              path.hasPrefix("/library/metadata/") else { return nil }
        var request = try request(path, credential: credential)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 404 { bytes.task.cancel(); return nil }
        guard status == 200 else { bytes.task.cancel(); throw LibraryError.invalidResponse }
        return try await HTTPPolicy.collect(bytes, limit: 20 * 1_024 * 1_024)
    }

    private struct Levels: Decodable {
        struct Container: Decodable {
            struct Level: Decodable {
                let value: Float
                enum CodingKeys: String, CodingKey { case value = "v" }
            }
            let level: [Level]
            enum CodingKeys: String, CodingKey { case level = "Level" }
        }
        let container: Container
        enum CodingKeys: String, CodingKey { case container = "MediaContainer" }
    }

    private func credential() throws -> Credential {
        guard let credential = try Credential.load(source.id, space: source.credentialSpace) else {
            throw PlaybackFailure.needsAuthorization(sourceID: source.id)
        }
        return credential
    }

    private func fetch(_ path: String, query: [URLQueryItem] = [], credential: Credential) async throws -> Container {
        guard let endpoint = source.endpoint else { throw LibraryError.invalidEndpoint }
        try await verifyServer()
        try Task.checkCancellation()
        let request = try request(path, query: query, credential: credential)
        return try await PlexAPI.json(Response.self, request, session: session, expectedOrigin: endpoint).mediaContainer
    }

    private func verifyServer() async throws {
        guard !verifiedIdentity else { return }
        guard let endpoint = source.endpoint else { throw LibraryError.invalidEndpoint }
        let version = try await PlexAPI.verifyIdentity(at: endpoint, sourceID: source.id, session: session)
        if let version = version?.split(separator: "-").first {
            supportsMP3 = String(version).compare("1.43.3.10896", options: .numeric) != .orderedAscending
        }
        verifiedIdentity = true
    }

    private func request(_ path: String, query: [URLQueryItem] = [], credential: Credential) throws -> URLRequest {
        guard let endpoint = source.endpoint, HTTPPolicy.isHTTP(endpoint),
              let url = URL(string: path, relativeTo: endpoint)?.absoluteURL,
              HTTPPolicy.sameOrigin(endpoint, url)
        else { throw LibraryError.invalidEndpoint }
        var request = URLRequest(url: url.appending(queryItems: query))
        PlexAPI.headers(&request, token: credential.secret)
        return request
    }

    private struct Response: Decodable {
        let mediaContainer: Container
        enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" }
    }

    private struct Container: Decodable {
        let directory: [Section]?
        let metadata: [Item]?
        let totalSize: Int?
        let offset: Int?
        let size: Int?
        enum CodingKeys: String, CodingKey {
            case totalSize, offset, size, directory = "Directory", metadata = "Metadata"
        }
    }

    private struct Section: Decodable {
        let key: String
        let type: String
    }

    private struct TrackMetadata: Encodable {
        let viewCount: Int?
        let userRating: Double?
        let updatedAt: Int64?
        let plexRevision: String?
        let albumKey: String?
        let artistKey: String?
    }

    private struct Item: Decodable {
        struct Medium: Decodable {
            struct Part: Decodable {
                struct Stream: Decodable {
                    let id: Int?
                    let streamType: Int
                    let selected: Bool?

                    enum CodingKeys: String, CodingKey { case id, streamType, selected }

                    init(from decoder: any Decoder) throws {
                        let values = try decoder.container(keyedBy: CodingKeys.self)
                        id = (try? values.decode(Int.self, forKey: .id))
                            ?? (try? values.decode(String.self, forKey: .id)).flatMap(Int.init)
                        streamType = try values.decode(Int.self, forKey: .streamType)
                        selected = try? values.decode(Bool.self, forKey: .selected)
                    }
                }
                let key: String
                let size: Int64?
                let streams: [Stream]?
                enum CodingKeys: String, CodingKey { case key, size, streams = "Stream" }

                init(from decoder: any Decoder) throws {
                    let values = try decoder.container(keyedBy: CodingKeys.self)
                    key = try values.decode(String.self, forKey: .key)
                    size = (try? values.decode(Int64.self, forKey: .size))
                        ?? (try? values.decode(String.self, forKey: .size)).flatMap(Int64.init)
                    streams = try? values.decode([Stream].self, forKey: .streams)
                }
            }
            let parts: [Part]
            enum CodingKeys: String, CodingKey { case parts = "Part" }
        }
        let ratingKey: String?
        let title: String?
        let type: String
        let grandparentTitle: String?
        let parentTitle: String?
        let grandparentRatingKey: String?
        let parentRatingKey: String?
        let duration: Int?
        let viewCount: Int?
        let userRating: Double?
        let updatedAt: Int64?
        let thumb: String?
        let parentThumb: String?
        let media: [Medium]?
        enum CodingKeys: String, CodingKey {
            case ratingKey, title, type, grandparentTitle, parentTitle, duration, viewCount, userRating, updatedAt, thumb, parentThumb
            case grandparentRatingKey, parentRatingKey
            case media = "Media"
        }
    }
}

enum PlexAPI {
    struct PIN: Decodable, Sendable {
        let id: Int
        let code: String
        let authToken: String?

        var authorizationURL: URL {
            var items = URLComponents()
            items.queryItems = [URLQueryItem(name: "clientID", value: clientID),
                URLQueryItem(name: "code", value: code),
                URLQueryItem(name: "context[device][product]", value: "Overtone")]
            var destination = URLComponents(string: "https://app.plex.tv/auth")!
            destination.percentEncodedFragment = "?" + (items.percentEncodedQuery ?? "")
            return destination.url!
        }
    }

    struct Server: Decodable, Sendable, Identifiable {
        struct Connection: Decodable, Sendable {
            let uri: URL
            let local: Bool
            let relay: Bool?
        }
        let name: String
        let clientIdentifier: String
        let provides: String
        let accessToken: String?
        let connections: [Connection]
        var id: String { clientIdentifier }
        var sourceID: UUID { PlexAPI.sourceID(for: id) }
    }

    static let clientID: String = {
        if let value = UserDefaults.standard.string(forKey: "plexClientID") { return value }
        let value = UUID().uuidString
        UserDefaults.standard.set(value, forKey: "plexClientID")
        return value
    }()

    static func headers(_ request: inout URLRequest, token: String? = nil) {
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Overtone", forHTTPHeaderField: "X-Plex-Product")
        request.setValue(clientID, forHTTPHeaderField: "X-Plex-Client-Identifier")
        request.setValue(token, forHTTPHeaderField: "X-Plex-Token")
    }

    static func pin() async throws -> PIN {
        var request = URLRequest(url: URL(string: "https://plex.tv/api/v2/pins?strong=true")!)
        request.httpMethod = "POST"
        headers(&request)
        let session = HTTPPolicy.session()
        defer { session.invalidateAndCancel() }
        return try await json(PIN.self, request, session: session)
    }

    static func servers(for pin: PIN) async throws -> [Server] {
        let session = HTTPPolicy.session()
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://plex.tv/api/v2/pins/\(pin.id)")!)
        headers(&request)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(120)
        while clock.now < deadline {
            try await Task.sleep(for: .seconds(1))
            if let token = try await json(PIN.self, request, session: session).authToken {
                var resources = URLRequest(url: URL(string: "https://plex.tv/api/v2/resources?includeHttps=1")!)
                headers(&resources, token: token)
                return try await json([Server].self, resources, session: session).filter {
                    $0.provides.split(separator: ",").contains("server")
                }
            }
        }
        throw LibraryError.credentials
    }

    static func endpoint(for server: Server, token: String, session: URLSession = HTTPPolicy.session()) async throws -> URL {
        defer { session.invalidateAndCancel() }
        let connections = server.connections.filter { HTTPPolicy.isHTTP($0.uri) && $0.relay != true }
            .sorted { rank($0) > rank($1) }
        for candidate in connections {
            try Task.checkCancellation()
            do {
                try await verifyIdentity(at: candidate.uri, sourceID: server.sourceID, session: session)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                continue
            }
            try Task.checkCancellation()
            var request = URLRequest(url: candidate.uri.appending(path: "library/sections"))
            request.timeoutInterval = 4
            headers(&request, token: token)
            if let (_, response) = try? await session.data(for: request),
               let http = response as? HTTPURLResponse, http.statusCode == 200,
               let finalURL = http.url, HTTPPolicy.sameOrigin(candidate.uri, finalURL) { return candidate.uri }
        }
        try Task.checkCancellation()
        throw LibraryError.invalidResponse
    }

    @discardableResult
    static func verifyIdentity(at endpoint: URL, sourceID: UUID, session: URLSession) async throws -> String? {
        struct Identity: Decodable {
            struct Container: Decodable {
                let machineIdentifier: String
                let version: String?
            }
            let mediaContainer: Container
            enum CodingKeys: String, CodingKey { case mediaContainer = "MediaContainer" }
        }
        guard HTTPPolicy.isHTTP(endpoint), let url = URL(string: "/identity", relativeTo: endpoint)?.absoluteURL else {
            throw LibraryError.invalidEndpoint
        }
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = http.url, HTTPPolicy.sameOrigin(endpoint, finalURL) else {
            bytes.task.cancel()
            throw LibraryError.invalidResponse
        }
        let data = try await HTTPPolicy.collect(bytes, limit: 64 * 1_024)
        let identity = try JSONDecoder().decode(Identity.self, from: data).mediaContainer
        guard Self.sourceID(for: identity.machineIdentifier) == sourceID else { throw LibraryError.wrongPlexServer }
        return identity.version
    }

    private static func sourceID(for identifier: String) -> UUID {
        UUID(uuidString: identifier) ?? SourceItemRef.stableUUID(Data("plex:\(identifier)".utf8))
    }

    private static func rank(_ connection: Server.Connection) -> Int {
        (connection.uri.scheme == "https" ? 2 : 0) + (connection.local ? 1 : 0)
    }

    static func json<Value: Decodable>(_ type: Value.Type, _ request: URLRequest, session: URLSession,
                                       expectedOrigin: URL? = nil) async throws -> Value {
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { throw LibraryError.invalidResponse }
        if let expectedOrigin {
            guard let responseURL = http.url, HTTPPolicy.sameOrigin(expectedOrigin, responseURL) else {
                throw LibraryError.invalidResponse
            }
        }
        return try JSONDecoder().decode(type, from: body)
    }
}
