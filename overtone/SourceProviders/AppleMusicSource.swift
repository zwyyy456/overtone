import Foundation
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

    static func search(_ term: String, source: Source) async throws -> [LibraryTrack] {
        try authorized()
        var request = MusicCatalogSearchRequest(term: term, types: [Song.self])
        request.limit = 25
        return try await request.response().songs.map {
            LibraryTrack(id: UUID(), reference: SourceItemRef(sourceID: source.id, namespace: "catalog", remoteID: $0.id.rawValue),
                         display: snapshot($0), source: source.name, kind: source.kind, available: true, favorite: false)
        }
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
    private var entries: [String: QueueEntry] = [:]

    var current: QueueEntry? {
        guard let id = player.queue.currentEntry?.id else { return nil }
        return entries[id]
    }

    var hasUnmappedEntry: Bool { player.queue.currentEntry != nil && current == nil }
    var position: Double { player.playbackTime }
    var status: MusicPlayer.PlaybackStatus { player.state.playbackStatus }

    var window: (tail: QueueEntry, remaining: Int)? {
        let queue = player.queue
        guard let currentID = queue.currentEntry?.id,
              let index = queue.entries.firstIndex(where: { $0.id == currentID }),
              let tailID = queue.entries.last?.id, let tail = entries[tailID] else { return nil }
        return (tail, queue.entries.distance(from: index, to: queue.entries.endIndex) - 1)
    }

    func append(_ songs: [(Song, QueueEntry)], after tail: UUID) {
        let queue = player.queue
        var items = queue.entries
        guard window?.tail.id == tail, let currentID = queue.currentEntry?.id,
              let index = items.firstIndex(where: { $0.id == currentID }) else { return }
        let history = items.distance(from: items.startIndex, to: index)
        if history > 1 {
            for item in items.prefix(history - 1) { entries.removeValue(forKey: item.id) }
            items.removeFirst(history - 1)
        }
        for (song, entry) in songs {
            let item = MusicPlayer.Queue.Entry(song)
            entries[item.id] = entry
            items.append(item)
        }
        queue.entries = items
    }

    func prepare(_ songs: [(Song, QueueEntry)], position: TimeInterval) async throws {
        let items = songs.map { MusicPlayer.Queue.Entry($0.0) }
        entries = Dictionary(uniqueKeysWithValues: zip(items, songs).map { ($0.id, $1.1) })
        player.state.repeatMode = MusicPlayer.RepeatMode.none
        player.state.shuffleMode = MusicPlayer.ShuffleMode.off
        player.queue = ApplicationMusicPlayer.Queue(items)
        try await player.prepareToPlay()
        try Task.checkCancellation()
        if position > 0 { player.playbackTime = position }
    }

    func play() async throws { try await player.play() }
    func pause() { player.pause() }
    func stop() { player.stop(); entries = [:] }
}
