import Foundation
import OvertoneCore
@preconcurrency import MusicKit

actor AppleMusicSource: MusicSourceProvider {
    let sourceID: UUID
    private var batch: MusicItemCollection<Song>?
    private var page = 0

    init(sourceID: UUID) { self.sourceID = sourceID }

    func capabilities(sourceID: UUID) async throws -> ProviderCapabilities {
        try Self.authorized()
        let subscription = try await MusicSubscription.current
        return subscription.canPlayCatalogContent ? [.protectedSystemPlayback] : []
    }

    func scanPage(_ request: ScanRequest) async throws -> ScanPage {
        try Self.authorized()
        let songs: MusicItemCollection<Song>
        if request.cursor == nil {
            var query = MusicLibraryRequest<Song>()
            query.limit = min(request.limit, 100)
            songs = try await query.response().items
            page = 0
        } else if let batch, let next = try await batch.nextBatch(limit: min(request.limit, 100)) {
            songs = next
        } else {
            throw LibraryError.invalidPage
        }
        batch = songs
        page += 1
        return ScanPage(items: songs.map {
            SourceTrackSnapshot(reference: SourceItemRef(sourceID: sourceID, namespace: "library", remoteID: $0.id.rawValue),
                                display: Self.snapshot($0), providerRevision: nil, metadataJSON: Data("{}".utf8))
        }, explicitDeletions: [], nextCursor: songs.hasNextBatch ? Data(String(page).utf8) : nil,
           completion: songs.hasNextBatch ? .morePages : .completeFullScope)
    }

    func resolve(_ reference: SourceItemRef, purpose: ResolvePurpose) async throws -> PlaybackPlan {
        try Self.authorized()
        guard purpose == .playback, ["library", "catalog"].contains(reference.namespace)
        else { throw PlaybackFailure.unsupportedRepresentation }
        return .appleMusic(MusicKitItemDescriptor(reference: reference, musicItemID: reference.remoteID))
    }

    static func song(_ item: MusicKitItemDescriptor) async throws -> Song {
        try authorized()
        let id = MusicItemID(item.musicItemID)
        let song: Song?
        if item.reference.namespace == "library" {
            var query = MusicLibraryRequest<Song>()
            query.filter(matching: \.id, equalTo: id)
            song = try await query.response().items.first
        } else {
            let query = MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: id)
            song = try await query.response().items.first
        }
        guard let song else { throw PlaybackFailure.unavailable(reference: item.reference) }
        return song
    }

    static func artistArtwork(named name: String, representativeTrack: SourceItemRef) async throws -> Artwork? {
        try authorized()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Check the local Apple Music library first (fast when artist artwork is already cached locally).
        var libraryQuery = MusicLibraryRequest<Artist>()
        libraryQuery.filter(matching: \.name, equalTo: trimmed)
        libraryQuery.limit = 5
        if let libraryArtists = try? await libraryQuery.response().items,
           let matched = matchedArtist(in: libraryArtists, named: trimmed),
           let artwork = matched.artwork {
            return artwork
        }
        try Task.checkCancellation()

        // 2. Resolve the catalog artist from the representative song to handle localized or homonymous names.
        let descriptor = MusicKitItemDescriptor(reference: representativeTrack, musicItemID: representativeTrack.remoteID)
        if let song = try? await Self.song(descriptor),
           let detailed = try? await song.with([.artists], preferredSource: .catalog),
           let artists = detailed.artists, !artists.isEmpty {
            try Task.checkCancellation()
            let candidate = matchedArtist(in: artists, named: trimmed) ?? (artists.count == 1 ? artists.first : nil)
            if let candidate {
                if let artwork = candidate.artwork { return artwork }
                let resource = MusicCatalogResourceRequest<Artist>(matching: \.id, equalTo: candidate.id)
                if let response = try? await resource.response(), let catalogArtist = response.items.first {
                    return catalogArtist.artwork
                }
            }
        }
        try Task.checkCancellation()

        // 3. Fall back to an exact-name catalog search for Artist.artwork.
        var search = MusicCatalogSearchRequest(term: trimmed, types: [Artist.self])
        search.limit = 5
        let response = try await search.response()
        try Task.checkCancellation()
        guard let matched = matchedArtist(in: response.artists, named: trimmed) else { return nil }
        if let artwork = matched.artwork { return artwork }
        let resource = MusicCatalogResourceRequest<Artist>(matching: \.id, equalTo: matched.id)
        let detailed = try await resource.response()
        try Task.checkCancellation()
        return detailed.items.first?.artwork
    }

    static func artistNameMatches(_ candidate: String, target: String) -> Bool {
        if candidate.compare(target, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
            return true
        }
        return normalizedArtistName(candidate) == normalizedArtistName(target)
    }

    private static func matchedArtist(in artists: MusicItemCollection<Artist>, named name: String) -> Artist? {
        artists.first { artistNameMatches($0.name, target: name) }
    }

    private static func normalizedArtistName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    static func search(_ term: String, source: Source) async throws -> [LibraryTrack] {
        try authorized()
        var request = MusicCatalogSearchRequest(term: term, types: [Song.self])
        request.limit = 25
        return try await request.response().songs.map {
            let reference = SourceItemRef(sourceID: source.id, namespace: "catalog", remoteID: $0.id.rawValue)
            let id = SourceItemRef.stableUUID(Data("\(source.id):catalog:\(reference.remoteID)".utf8))
            return LibraryTrack(id: id, reference: reference, display: snapshot($0), source: source.name,
                                kind: source.kind, available: true, favorite: false)
        }
    }

    static func addToLibrary(_ reference: SourceItemRef) async throws -> SourceTrackSnapshot {
        try authorized()
        let country = try await MusicDataRequest.currentCountryCode
        let catalog = URL(string: "https://api.music.apple.com/v1/catalog")!
        let songURL = catalog.appending(component: country).appending(component: "songs").appending(component: reference.remoteID)
        var lookup = URLComponents(url: songURL, resolvingAgainstBaseURL: false)!
        lookup.queryItems = [URLQueryItem(name: "include", value: "library")]
        let readback = MusicDataRequest(urlRequest: URLRequest(url: lookup.url!))

        // Resolve existing membership before sending a write, including when retrying an earlier add.
        if let track = try await libraryTrack(readback, sourceID: reference.sourceID) { return track }

        var endpoint = URLComponents(string: "https://api.music.apple.com/v1/me/library")!
        endpoint.queryItems = [URLQueryItem(name: "ids[songs]", value: reference.remoteID)]
        var request = URLRequest(url: endpoint.url!)
        request.httpMethod = "POST"
        try Task.checkCancellation()
        _ = try await MusicDataRequest(urlRequest: request).response()

        // An accepted write may take time to appear through the library relationship.
        for delay in [0, 1, 2, 4, 8] {
            try await Task.sleep(for: .seconds(delay))
            if let track = try await libraryTrack(readback, sourceID: reference.sourceID) { return track }
        }
        throw LibraryError.musicLibraryPending
    }

    private struct CatalogLibraryResponse: Decodable {
        struct CatalogSong: Decodable {
            struct Relationships: Decodable {
                struct Library: Decodable {
                    let data: [LibrarySong]
                }
                let library: Library?
            }
            let relationships: Relationships?
        }

        struct LibrarySong: Decodable {
            struct Attributes: Decodable {
                let name: String
                let artistName: String
                let albumName: String?
                let durationInMillis: Int?
            }
            let id: String
            let attributes: Attributes
        }
        let data: [CatalogSong]
    }

    private static func libraryTrack(_ request: MusicDataRequest, sourceID: UUID) async throws -> SourceTrackSnapshot? {
        let response = try await request.response()
        let result = try JSONDecoder().decode(CatalogLibraryResponse.self, from: response.data)
        guard let song = result.data.first?.relationships?.library?.data.first else { return nil }
        let display = TrackSnapshot(title: song.attributes.name, artists: [song.attributes.artistName],
                                    album: song.attributes.albumName,
                                    duration: song.attributes.durationInMillis.map { Double($0) / 1_000 })
        return SourceTrackSnapshot(reference: .init(sourceID: sourceID, namespace: "library", remoteID: song.id),
                                   display: display, providerRevision: nil, metadataJSON: Data("{}".utf8))
    }

    private static func snapshot(_ song: Song) -> TrackSnapshot {
        TrackSnapshot(title: song.title, artists: [song.artistName], album: song.albumTitle, duration: song.duration)
    }

    private static func authorized() throws {
        guard MusicAuthorization.currentStatus == .authorized else { throw LibraryError.musicAuthorization }
    }
}

@MainActor
final class MusicPlayback {
    private let player = ApplicationMusicPlayer.shared
    private var entries: [QueueEntry] = []

    var current: QueueEntry? {
        guard let index = currentIndex(in: player.queue) else { return nil }
        return entries[index]
    }

    var hasUnmappedEntry: Bool { player.queue.currentEntry != nil && current == nil }
    var position: Double { player.playbackTime }
    var status: MusicPlayer.PlaybackStatus { player.state.playbackStatus }

    var window: (tail: QueueEntry, remaining: Int)? {
        guard let index = currentIndex(in: player.queue), let tail = entries.last else { return nil }
        return (tail, entries.count - index - 1)
    }

    func append(_ songs: [(Song, QueueEntry)], after tail: UUID) {
        let queue = player.queue
        guard entries.last?.id == tail, let index = currentIndex(in: queue) else { return }
        var items = queue.entries
        let trimmed = max(0, index - 1)
        items.removeFirst(trimmed)
        entries.removeFirst(trimmed)
        items.append(contentsOf: songs.map { MusicPlayer.Queue.Entry($0.0) })
        entries.append(contentsOf: songs.map(\.1))
        queue.entries = items
    }

    private func currentIndex(in queue: ApplicationMusicPlayer.Queue) -> Int? {
        guard let id = queue.currentEntry?.id else { return nil }
        return Self.currentIndex(id: id, in: queue.entries.map(\.id), expectedCount: entries.count)
    }

    // MusicKit can replace submitted IDs during preparation. Find the active
    // occurrence in the live queue and use its position in the submitted order.
    static func currentIndex(id: String, in liveIDs: [String], expectedCount: Int) -> Int? {
        guard liveIDs.count == expectedCount else { return nil }
        return liveIDs.firstIndex(of: id)
    }

    func prepare(_ songs: [(Song, QueueEntry)], position: TimeInterval) async throws {
        let items = songs.map { MusicPlayer.Queue.Entry($0.0) }
        player.state.repeatMode = MusicPlayer.RepeatMode.none
        player.state.shuffleMode = MusicPlayer.ShuffleMode.off
        player.queue = ApplicationMusicPlayer.Queue(items)
        try await player.prepareToPlay()
        try Task.checkCancellation()
        entries = songs.map(\.1)
        if position > 0 { player.playbackTime = position }
    }

    func play() async throws { try await player.play() }
    func pause() { player.pause() }
    func stop() { player.stop(); entries = [] }
}
