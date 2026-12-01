import CloudKit
import Foundation
import GRDB
import Testing
import OvertoneCore
@testable import overtone

struct CloudLibraryTests {
    @Test func catalogFavoritesKeepTheirSnapshotAndPreferencesWithoutALibraryIndex() async throws {
        let pair = try TestLibraries()
        defer { pair.remove() }
        let source = Source(id: UUID(), kind: .appleMusic, name: "Apple Music")
        let catalog = LibraryTrack(id: UUID(),
            reference: SourceItemRef(sourceID: source.id, namespace: "catalog", remoteID: "123"),
            display: TrackSnapshot(title: "晴天", artists: ["周杰倫"], album: "葉惠美"),
            source: source.name, kind: source.kind, available: true, favorite: false)
        try await pair.a.save(source)
        let librarySong = SourceTrackSnapshot(reference: SourceItemRef(sourceID: source.id, namespace: "library", remoteID: "123"),
            display: TrackSnapshot(title: "Library Song", artists: []), providerRevision: nil, metadataJSON: Data("{}".utf8))
        try await pair.a.scan(source, provider: FixtureProvider(item: librarySong))
        let indexed = try #require(try await pair.a.tracks().first)
        try await pair.a.favorite(indexed, value: true)
        try await pair.a.rate(indexed, 2)
        try await pair.a.favorite(catalog, value: true)
        try await pair.a.rate(catalog, 4)
        try await pair.a.createPlaylist("Shared")
        let playlist = try #require(try await pair.a.playlists().first)
        try await pair.a.add(catalog, to: playlist.id)

        let annotated = try #require(try await pair.a.applyingCatalogPreferences(to: [catalog], sourceID: source.id).first)
        #expect(annotated.favorite)
        #expect(annotated.rating == 4)
        #expect(try await pair.a.tracks(LibraryQuery(scope: .favorites, search: "Library")).map(\.reference) == [librarySong.reference])
        #expect(try await pair.a.tracks(LibraryQuery(scope: .favorites, search: "晴天")).map(\.reference) == [catalog.reference])

        for upload in try await pair.a.cloudPrepare(pair.a.cloudPendingKeys()) {
            try await pair.b.cloudReceive(upload.record, systemFields: nil)
        }
        let saved = try #require(try await pair.b.tracks(LibraryQuery(scope: .favorites, search: "周杰倫")).first)
        #expect(saved.reference == catalog.reference)
        #expect(saved.display == catalog.display)
        #expect(saved.rating == 4)
        #expect(!saved.available)

        try await pair.b.save(source)
        #expect(try await pair.b.tracks(LibraryQuery(scope: .favorites, search: "晴天")).first?.available == true)
        #expect(try await pair.b.playlistTracks(playlist.id).first?.reference == catalog.reference)
        #expect(try await pair.b.playlistTracks(playlist.id).first?.available == true)
        try await pair.b.favorite(saved, value: false)
        #expect(try await pair.b.tracks(LibraryQuery(scope: .favorites, search: "晴天")).isEmpty)
    }

    @Test func remoteSourceDeletionCancelsALateScanPageAndRetiresItsOfflineCopy() async throws {
        let pair = try TestLibraries()
        defer { pair.remove() }
        let source = Source(id: UUID(), kind: .webDAV, name: "Fixture")
        try await pair.a.save(source)
        let track = try await indexed(source, in: pair.b)
        try await pair.b.createPlaylist("Shared")
        let playlist = try #require(try await pair.b.playlists().first)
        try await pair.b.add(track, to: playlist.id)

        let offline = pair.folder.appending(component: "Offline")
        try FileManager.default.createDirectory(at: offline, withIntermediateDirectories: true)
        let working = offline.appending(component: "fixture.partial")
        let file = offline.appending(component: "fixture")
        try Data([1]).write(to: working)
        let origin = try await pair.b.downloadOrigin(for: track.reference)
        try #require(try await pair.b.stageDownload(for: track.reference, working: working, destination: file,
                                                    length: 1, etag: "\"fixture\"", observed: origin))
        try FileManager.default.moveItem(at: working, to: file)
        _ = try await pair.b.finishDownload(file)

        try await pair.a.removeSource(source.id)
        let upload = try #require(try await pair.a.cloudPrepare([CloudKey(.source, source.id)]).first)
        let latePage = SourceTrackSnapshot(reference: track.reference, display: TrackSnapshot(title: "Late Title", artists: []),
                                           providerRevision: nil, metadataJSON: Data("{}".utf8))
        await #expect(throws: CancellationError.self) {
            try await pair.b.scan(source, provider: FixtureProvider(item: latePage, beforePage: { [library = pair.b] in
                try await library.cloudReceive(upload.record, systemFields: nil)
            }))
        }
        try await pair.b.pool.read { db in
            let scanState = try String.fetchOne(db, sql: "SELECT state FROM scan_run ORDER BY id DESC LIMIT 1")
            let title = try String.fetchOne(db, sql: "SELECT effective_title FROM source_track")
            #expect(scanState == "cancelled")
            #expect(title == track.display.title)
        }
        #expect(try await pair.b.cachedFile(for: track.reference, in: offline) == nil)
        #expect(try await pair.b.removeDeletedSourceDownloads() == [file.lastPathComponent])
        #expect(try await pair.b.removeDeletedSourceDownloads().isEmpty)
        let retained = try #require(try await pair.b.playlistTracks(playlist.id).first)
        #expect(retained.reference == track.reference)
        #expect(retained.display == track.display)
        #expect(!retained.available)
    }

    @Test func itemArrivingFirstRetainsItsSnapshotAndReusesTheSourceID() async throws {
        let pair = try TestLibraries()
        defer { pair.remove() }
        let source = Source(id: UUID(), kind: .webDAV, name: "NAS", endpoint: URL(string: "https://fixture.invalid/vault"),
                            bookmark: Data("device-bookmark".utf8))
        let track = try await indexed(source, in: pair.a)
        try await pair.a.createPlaylist("Shared")
        let playlist = try #require(try await pair.a.playlists().first)
        try await pair.a.add(track, to: playlist.id)
        let outgoing = try await pair.a.cloudPrepare(pair.a.cloudPendingKeys())
        let item = try #require(outgoing.first { $0.record.key.kind == .item })
        let sourceRecord = try #require(outgoing.first { $0.record.key.kind == .source })
        let playlistRecord = try #require(outgoing.first { $0.record.key.kind == .playlist })
        let encoded = String(decoding: try JSONEncoder().encode(sourceRecord.record), as: UTF8.self)
        #expect(!encoded.contains("fixture.invalid"))
        #expect(!encoded.contains("bookmark"))

        try await pair.b.cloudReceive(item.record, systemFields: Data([1]))
        let unresolved = try #require(try await pair.b.playlistTracks(playlist.id).first)
        #expect(unresolved.reference == track.reference)
        #expect(unresolved.display == track.display)
        #expect(!unresolved.available)
        #expect(try await pair.b.cloudPendingKeys().isEmpty)

        try await pair.b.cloudReceive(playlistRecord.record, systemFields: nil)
        try await pair.b.cloudReceive(sourceRecord.record, systemFields: nil)
        let unbound = try #require(try await pair.b.sources().first)
        #expect(unbound.id == source.id)
        #expect(unbound.endpoint == nil)
        #expect(unbound.bookmark == nil)
        #expect(!unbound.isBound)
        _ = try await indexed(source, in: pair.b)
        #expect(try await pair.b.sources().map(\.id) == [source.id])
        #expect(try await pair.b.playlistTracks(playlist.id).first?.available == true)

        try await pair.b.disconnectSource(source.id)
        #expect(try await pair.b.cloudPendingKeys().isEmpty)
        #expect(try await pair.b.playlistTracks(playlist.id).first?.available == false)
        try await pair.b.removeSource(source.id)
        #expect(try await pair.b.sources().isEmpty)
        #expect(try await pair.b.playlistTracks(playlist.id).first?.reference == track.reference)
        #expect(try await pair.b.cloudPendingKeys() == [sourceRecord.record.key])
    }

    @Test func concurrentFieldsMergeAndAnOldAcknowledgementLeavesTheNewEditDirty() async throws {
        let pair = try TestLibraries()
        defer { pair.remove() }
        let source = Source(id: UUID(), kind: .local, name: "Fixture")
        let first = try await indexed(source, in: pair.a)
        let second = try await indexed(source, in: pair.b)
        try await pair.a.setText(first, field: .title, change: .set("New title"))
        try await pair.b.setText(second, field: .artist, change: .set("New artist"))

        func asset(_ library: Library) async throws -> CloudUpload {
            let pending = try await library.cloudPendingKeys().filter { $0.kind == .asset }
            return try #require(try await library.cloudPrepare(pending).first)
        }
        let editedTitle = try await asset(pair.a)
        let editedArtist = try await asset(pair.b)
        try await pair.a.cloudReceive(editedArtist.record, systemFields: Data([2]))
        try await pair.b.cloudReceive(editedTitle.record, systemFields: Data([2]))
        for library in [pair.a, pair.b] {
            let track = try #require(try await library.tracks(search: "New artist").first)
            #expect(track.display.title == "New title")
            #expect(track.display.artists == ["New artist"])
        }

        try await pair.a.setText(first, field: .title, change: .inherit)
        try await pair.a.cloudAcknowledge(editedTitle.record.key, revision: editedTitle.revision, systemFields: Data([3]))
        let reopened = try pair.reopenFirst()
        let newest = try await asset(reopened)
        #expect(newest.revision > editedTitle.revision)
        #expect(newest.systemFields == Data([3]))
        try await pair.b.cloudReceive(newest.record, systemFields: nil)
        let inherited = try #require(try await pair.b.tracks().first)
        #expect(inherited.display.title == "Fixture Song")
        #expect(inherited.display.artists == ["New artist"])

        try await reopened.cloudAcknowledge(newest.record.key, revision: newest.revision, systemFields: Data([4]))
        #expect(try await reopened.cloudPendingKeys().allSatisfy { $0.kind != .asset })
        let serialized = Data([0, 1, 2])
        try await reopened.saveCloudSerialization(serialized)
        #expect(try await pair.reopenFirst().cloudSerialization() == serialized)
    }

    @Test func mergingDuringASaveKeepsTheNewPayloadAndServerChangeTag() async throws {
        let pair = try TestLibraries()
        defer { pair.remove() }
        let source = Source(id: UUID(), kind: .local, name: "Fixture")
        let trackA = try await indexed(source, in: pair.a)
        let trackB = try await indexed(source, in: pair.b)
        try await pair.a.setText(trackA, field: .title, change: .set("A title"))
        try await pair.b.setText(trackB, field: .artist, change: .set("B artist"))
        let outgoing = try await pair.a.cloudPrepare(pair.a.cloudPendingKeys())
        let sent = try #require(outgoing.first { $0.record.key.kind == .asset })
        let key = sent.record.key
        let server = try #require(try await pair.b.cloudPrepare([key]).first)

        try await pair.a.cloudReceive(server.record, systemFields: Data([2]), modifiedAt: 20)
        try await pair.a.cloudAcknowledge(key, revision: sent.revision, systemFields: Data([1]), modifiedAt: 10)
        let retry = try #require(try await pair.a.cloudPrepare([key]).first)
        #expect(retry.revision > sent.revision)
        #expect(retry.systemFields == Data([2]))
        #expect(try await pair.a.tracks().first?.display.title == "A title")
        #expect(try await pair.a.tracks().first?.display.artists == ["B artist"])

        try await pair.a.cloudReceive(server.record, systemFields: Data([2]), modifiedAt: 20)
        #expect(try await pair.a.cloudPrepare([key]).first?.revision == retry.revision)
        try await pair.a.cloudAcknowledge(key, revision: retry.revision, systemFields: Data([3]), modifiedAt: 30)
        try await pair.a.cloudReceive(server.record, systemFields: Data([2]), modifiedAt: 20)
        #expect(try await pair.a.cloudPrepare([key]).isEmpty)

        try await pair.a.cloudReceive(server.record, systemFields: Data([4]), modifiedAt: 40)
        let reasserted = try #require(try await pair.a.cloudPrepare([key]).first)
        #expect(reasserted.revision > retry.revision)
        #expect(reasserted.systemFields == Data([4]))
        #expect(reasserted.record == retry.record)

        try await pair.b.cloudReceive(retry.record, systemFields: Data([3]), modifiedAt: 30)
        #expect(try await pair.b.tracks().first?.display.title == "A title")
        #expect(try await pair.b.tracks().first?.display.artists == ["B artist"])
    }

    @Test func playlistMovesAndTombstonesWinAgainstOlderMoves() async throws {
        let pair = try TestLibraries()
        defer { pair.remove() }
        let track = try await indexed(Source(id: UUID(), kind: .local, name: "Music"), in: pair.a)
        try await pair.a.createPlaylist("Tracks")
        let playlist = try #require(try await pair.a.playlists().first)
        try await pair.a.add(track, to: playlist.id)
        try await pair.a.add(track, to: playlist.id)
        let originals = try await pair.a.playlistTracks(playlist.id)
        #expect(originals.count == 2)

        for upload in try await pair.a.cloudPrepare(pair.a.cloudPendingKeys()) {
            try await pair.b.cloudReceive(upload.record, systemFields: nil)
        }
        try await pair.a.movePlaylistItem(originals[1].id, within: playlist.id, by: -1)
        #expect(try await pair.a.playlistTracks(playlist.id).map(\.id) == originals.reversed().map(\.id))
        let movedKey = CloudKey(.item, originals[1].id)
        let moved = try #require(try await pair.a.cloudPrepare([movedKey]).first)
        try await pair.b.removeItem(originals[1].id)
        try await pair.b.cloudReceive(moved.record, systemFields: nil)
        #expect(try await pair.b.playlistTracks(playlist.id).map(\.id) == [originals[0].id])

        let deleted = try #require(try await pair.b.cloudPrepare([movedKey]).first)
        try await pair.a.cloudReceive(deleted.record, systemFields: nil)
        #expect(try await pair.a.playlistTracks(playlist.id).map(\.id) == [originals[0].id])
        try await pair.a.add(track, to: playlist.id)
        #expect(try await pair.a.playlistTracks(playlist.id).count == 2)
    }

    @Test func equalPositionsAndConcurrentMovesConvergeRegardlessOfDeliveryOrder() async throws {
        let pair = try TestLibraries()
        defer { pair.remove() }
        let playlist = UUID()
        let reference = SourceItemRef(sourceID: UUID(), namespace: "file", remoteID: "sample.flac")
        let snapshot = TrackSnapshot(title: "Shared", artists: [])
        let asset = UUID()
        let a = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let initial = CloudStamp(counter: 1, device: a)
        var first = CloudRecord.Item(id: a, playlistID: playlist, assetID: asset, reference: reference,
                                    snapshot: snapshot, position: .init(value: "5", version: initial))
        let second = CloudRecord.Item(id: b, playlistID: playlist, assetID: asset, reference: reference,
                                     snapshot: snapshot, position: .init(value: "5", version: initial))
        for record in [first, second] { try await pair.a.cloudReceive(.item(record), systemFields: nil) }
        for record in [second, first] { try await pair.b.cloudReceive(.item(record), systemFields: nil) }
        #expect(try await pair.a.playlistTracks(playlist).map(\.id) == [a, b])
        #expect(try await pair.b.playlistTracks(playlist).map(\.id) == [a, b])
        #expect(try await pair.a.cloudPendingKeys().isEmpty)

        first.position = .init(value: "1", version: .init(counter: 2, device: a))
        var winning = first
        winning.position = .init(value: "9", version: .init(counter: 2, device: b))
        for record in [first, winning] { try await pair.a.cloudReceive(.item(record), systemFields: nil) }
        for record in [winning, first] { try await pair.b.cloudReceive(.item(record), systemFields: nil) }
        #expect(try await pair.a.playlistTracks(playlist).map(\.id) == [b, a])
        #expect(try await pair.b.playlistTracks(playlist).map(\.id) == [b, a])
    }

    @Test(.timeLimit(.minutes(1))) func committedOutboxIsObservableAndCKRecordKeepsItsIdentity() async throws {
        let pair = try TestLibraries()
        defer { pair.remove() }
        var outbox = pair.a.observeCloudPendingKeys().makeAsyncIterator()
        #expect(try await outbox.next() == [])
        let source = Source(id: UUID(), kind: .local, name: "Fixture")
        try await pair.a.save(source)
        let key = CloudKey(.source, source.id)
        #expect(try await outbox.next() == [key])
        let upload = try #require(try await pair.a.cloudPrepare([key]).first)
        let zone = CKRecordZone.ID(zoneName: "FixtureZone", ownerName: CKCurrentUserDefaultName)
        let record = try CloudRecordCodec.make(upload, zoneID: zone)
        let metadata = CloudRecordCodec.systemFields(record)
        try await pair.b.cloudReceive(upload.record, systemFields: metadata)
        try await pair.b.save(Source(id: source.id, kind: .local, name: "Renamed"))
        let editing = try #require(try await pair.b.cloudPrepare([key]).first)
        let revised = try CloudRecordCodec.make(editing, zoneID: zone)
        #expect(revised.recordID == record.recordID)
        #expect(try CloudRecordCodec.payload(revised, zoneID: zone) == editing.record)
    }

    @Test func distinctCloudAccountsUseSeparateLibrarySpaces() {
        let access = CloudLibraryAccess(identifier: "iCloud.example.fixture")
        let a = access.scope(for: CKRecord.ID(recordName: "fixture-user-a"))
        let b = access.scope(for: CKRecord.ID(recordName: "fixture-user-b"))
        let base = URL(fileURLWithPath: "/tmp/overtone-test-library", isDirectory: true)
        #expect(a != b)
        #expect(access.directory(in: base, scope: a) != access.directory(in: base, scope: b))
        #expect(access.directory(in: base, scope: nil) == base)
    }

    private func indexed(_ source: Source, in library: Library) async throws -> LibraryTrack {
        try await library.save(source)
        let item = SourceTrackSnapshot(reference: SourceItemRef(sourceID: source.id, namespace: source.kind == .webDAV ? "path" : "file",
                                                                 remoteID: "sample.flac"),
            display: TrackSnapshot(title: "Fixture Song", artists: ["Fixture Artist"]), providerRevision: nil, metadataJSON: Data("{}".utf8))
        try await library.scan(source, provider: FixtureProvider(item: item))
        return try #require(try await library.tracks().first)
    }
}

private final class TestLibraries {
    let folder: URL
    let schema: URL
    let a: Library
    let b: Library
    private var reopened: [Library] = []

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        a = try Library(directory: folder.appending(path: "A"), schema: schema)
        b = try Library(directory: folder.appending(path: "B"), schema: schema)
    }

    func reopenFirst() throws -> Library {
        let library = try Library(directory: folder.appending(path: "A"), schema: schema)
        reopened.append(library)
        return library
    }

    func remove() {
        do {
            for library in reopened + [a, b] { try library.pool.close() }
            try FileManager.default.removeItem(at: folder)
        } catch {
            Issue.record("Could not close and remove the test libraries: \(error)")
        }
    }
}

private struct FixtureProvider: MusicSourceProvider {
    let item: SourceTrackSnapshot
    var beforePage: @Sendable () async throws -> Void = {}
    func capabilities(sourceID: UUID) async throws -> ProviderCapabilities { [.authoritativeFullScan] }
    func scanPage(_ request: ScanRequest) async throws -> ScanPage {
        try await beforePage()
        return ScanPage(items: [item], explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
    }
    func resolve(_ reference: SourceItemRef, purpose: ResolvePurpose) async throws -> PlaybackPlan {
        throw PlaybackFailure.unavailable(reference: reference)
    }
}
