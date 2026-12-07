import Foundation
import GRDB
import Testing
import OvertoneCore
@testable import overtone

struct LibraryScanTests {
    @Test func indexesConfirmedAppleMusicSongDuringAFullScan() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .appleMusic, name: "Apple Music")
        try await library.save(source)
        let song = SourceTrackSnapshot(reference: .init(sourceID: source.id, namespace: "library", remoteID: "i.fixture"),
                                       display: .init(title: "Fixture Song", artists: ["Artist"], album: "Album"),
                                       providerRevision: nil, metadataJSON: Data("{}".utf8))

        try await library.scan(source, provider: ScanStub { _ in
            try await library.indexAppleMusicLibrarySong(song, source: source)
            return .init(items: [], explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
        })
        let indexed = try #require(try await library.tracks(search: "Fixture Song", source: source.id).first)
        #expect(indexed.reference == song.reference)
        #expect(indexed.available)
        #expect(try await library.pool.read { db in
            try String.fetchOne(db, sql: "SELECT availability FROM source_track")
        } == "available")

        try await library.scan(source, provider: ScanStub { _ in
            .init(items: [song], explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
        })
        #expect(try await library.tracks(source: source.id).map(\.id) == [indexed.id])
    }

    @Test func collectionQueriesKeepSourcesFoldersAndProviderIdentitiesSeparate() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer { try? library.pool.close() }
        let plex = Source(id: UUID(), kind: .plex, name: "Plex Fixture")
        let local = Source(id: UUID(), kind: .local, name: "Local Fixture")
        for source in [plex, local] { try await library.save(source) }

        func scanPlex(_ payloads: [String]) async throws {
            let items = payloads.enumerated().map { index, payload in
                SourceTrackSnapshot(reference: .init(sourceID: plex.id, namespace: "ratingKey", remoteID: String(index + 1)),
                    display: .init(title: "Plex Song \(index + 1)", artists: ["Artist"], album: "Album"),
                    providerRevision: nil, metadataJSON: Data(payload.utf8))
            }
            try await library.scan(plex, provider: ScanStub { _ in
                .init(items: items, explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
            })
        }
        try await scanPlex(["{}", "{}"])
        let localItems = ["One/First.flac", "One/Second.flac", "Two/Third.flac"].map {
            SourceTrackSnapshot(reference: .init(sourceID: local.id, namespace: "file", remoteID: $0),
                display: .init(title: $0, artists: [$0 == "One/Second.flac" ? "Guest" : "Artist"], album: "Album"), providerRevision: nil,
                metadataJSON: Data("{}".utf8))
        }
        try await library.scan(local, provider: ScanStub { _ in
            .init(items: localItems, explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
        })
        #expect(try await library.collections(.albums, search: "", offset: 0).count == 3)
        try await scanPlex([#"{"albumKey":"100","artistKey":"200"}"#, #"{"albumKey":"101","artistKey":"200"}"#])
        let albums = try await library.collections(.albums, search: "album", offset: 0)
        #expect(albums.count == 4)
        let artists = try await library.collections(.artists, search: "", offset: 0)
        #expect(artists.count == 3)

        let plexAlbum = try #require(albums.first { $0.scope == .album(sourceID: plex.id, key: "provider:101") })
        #expect(plexAlbum.representativeTrack == SourceItemRef(sourceID: plex.id, namespace: "ratingKey", remoteID: "2"))
        let plexTracks = try await library.tracks(LibraryQuery(scope: plexAlbum.scope))
        #expect(plexTracks.map(\.reference.remoteID) == ["2"])
        let plexTrack = try #require(plexTracks.first)
        try await library.setText(plexTrack, field: .album, change: .set("New Album"))
        #expect(try await library.tracks(LibraryQuery(scope: plexAlbum.scope)).isEmpty)
        #expect(try await library.collections(.albums, search: "New Album", offset: 0).count == 1)
        try await library.setText(plexTrack, field: .album, change: .inherit)
        #expect(try await library.tracks(LibraryQuery(scope: plexAlbum.scope)).map(\.reference.remoteID) == ["2"])
        let plexArtist = try #require(artists.first { $0.scope == .artist(sourceID: plex.id, key: "provider:200") })
        #expect(plexArtist.representativeTrack == SourceItemRef(sourceID: plex.id, namespace: "ratingKey", remoteID: "1"))
        #expect(try await library.tracks(LibraryQuery(scope: plexArtist.scope, search: "Song 2")).map(\.reference.remoteID) == ["2"])
        let localAlbum = try #require(albums.first {
            guard $0.source == local.name, case let .album(album) = $0.summary else { return false }
            return album.trackCount == 2
        })
        #expect(localAlbum.representativeTrack == SourceItemRef(sourceID: local.id, namespace: "file", remoteID: "One/First.flac"))
        #expect(try await library.tracks(LibraryQuery(scope: localAlbum.scope)).map(\.reference.remoteID)
            == ["One/First.flac", "One/Second.flac"])

        try await library.pool.write { db in
            try db.execute(sql: "UPDATE source_track SET album_group_key = NULL, artist_group_key = NULL")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'source-collection-keys'")
        }
        try library.pool.close()
        let reopened = try Library(directory: folder, schema: schema)
        defer { try? reopened.pool.close() }
        #expect(try await reopened.collections(.albums, search: "", offset: 0).map(\.scope) == albums.map(\.scope))
    }

    @Test(arguments: [false, true])
    func rebindRejectsAnOldScanPageEvenWhenTheAddressIsUnchanged(changeAddress: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let oldBinding = Source(id: UUID(), kind: .webDAV, name: "Fixture", endpoint: URL(string: "https://old.fixture.invalid"))
        var newBinding = oldBinding
        if changeAddress { newBinding.endpoint = URL(string: "https://new.fixture.invalid") }
        let replacement = newBinding
        let reference = SourceItemRef(sourceID: oldBinding.id, namespace: "path", remoteID: "song.mp3")
        func page(_ title: String) -> ScanPage {
            let item = SourceTrackSnapshot(reference: reference, display: TrackSnapshot(title: title, artists: []),
                                           providerRevision: nil, metadataJSON: Data("{}".utf8))
            return .init(items: [item], explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
        }
        try await library.save(oldBinding)
        let originalPage = page("Original")
        try await library.scan(oldBinding, provider: ScanStub { _ in originalPage })

        let latePage = page("Late Old Page")
        await #expect(throws: CancellationError.self) {
            try await library.scan(oldBinding, provider: ScanStub { _ in
                try await library.disconnectSource(oldBinding.id)
                try await library.save(replacement)
                return latePage
            })
        }
        #expect(try await library.tracks().first?.display.title == "Original")
        if changeAddress {
            await #expect(throws: CancellationError.self) {
                try await library.scan(oldBinding, provider: ScanStub { _ in
                    Issue.record("An obsolete binding reached the provider")
                    return latePage
                })
            }
        }
        let currentPage = page("Current")
        try await library.scan(replacement, provider: ScanStub { _ in currentPage })
        #expect(try await library.tracks().first?.display.title == "Current")
    }

    @Test func plexStatisticsRefreshWithoutOverwritingTheLocalRating() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .plex, name: "Fixture")
        let reference = SourceItemRef(sourceID: source.id, namespace: "ratingKey", remoteID: "42")
        try await library.save(source)
        func scan(plays: Int, rating: Double) async throws {
            let payload = Data("""
                {"viewCount":\(plays),"userRating":\(rating)}
                """.utf8)
            let track = SourceTrackSnapshot(reference: reference, display: TrackSnapshot(title: "Song", artists: []),
                                            providerRevision: nil, metadataJSON: payload)
            try await library.scan(source, provider: ScanStub { _ in
                .init(items: [track], explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
            })
        }
        try await scan(plays: 0, rating: 4.5)
        #expect(try await library.plexStatistics(for: reference) == .init(viewCount: 0, userRating: 4.5))
        let track = try #require(try await library.tracks().first)
        try await library.rate(track, 3)
        try await scan(plays: 7, rating: 8)
        #expect(try await library.plexStatistics(for: reference) == .init(viewCount: 7, userRating: 8))
        #expect(try await library.tracks().first?.rating == 3)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingAScanBeforeItsFinalPageKeepsTheCommittedGeneration() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .webDAV, name: "Fixture")
        let reference = SourceItemRef(sourceID: source.id, namespace: "path", remoteID: "song.mp3")
        let existing = SourceTrackSnapshot(reference: reference, display: TrackSnapshot(title: "Song", artists: []),
                                           providerRevision: nil, metadataJSON: Data("{}".utf8))
        try await library.save(source)
        try await library.scan(source, provider: ScanStub { _ in
            .init(items: [existing], explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
        })

        let (started, signal) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let scan = Task {
            try await library.scan(source, provider: ScanStub { _ in
                signal.yield()
                var iterator = released.makeAsyncIterator()
                _ = await iterator.next()
                return .init(items: [], explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
            })
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        scan.cancel()
        release.finish()
        signal.finish()
        await #expect(throws: CancellationError.self) { try await scan.value }

        try await library.pool.read { db in
            let committed = try Int.fetchOne(db, sql: "SELECT committed_generation FROM scan_scope")
            let state = try String.fetchOne(db, sql: "SELECT state FROM scan_run ORDER BY id DESC LIMIT 1")
            let availability = try String.fetchOne(db, sql: "SELECT availability FROM source_track")
            #expect(committed == 1)
            #expect(state == "cancelled")
            #expect(availability == "available")
        }
    }

    @Test func localImportPublishesOnlyAfterAllCopiesAndPreservesExistingNames() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let imported = folder.appending(component: "Imported")
        let incoming = folder.appending(component: "Incoming")
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = imported.appending(component: "Same.mp3")
        let duplicate = incoming.appending(component: "Same.mp3")
        let missing = incoming.appending(component: "Missing.mp3")
        try Data([1]).write(to: original)
        try Data([2]).write(to: duplicate)

        await #expect(throws: CocoaError.self) { try await LocalImport.prepare([duplicate, missing], in: imported) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: imported.path) == ["Same.mp3"])

        let staged = try await LocalImport.prepare([duplicate], in: imported)
        let visible = try FileManager.default.contentsOfDirectory(at: imported, includingPropertiesForKeys: nil,
                                                                   options: .skipsHiddenFiles)
        #expect(visible.map(\.lastPathComponent) == ["Same.mp3"])
        let copy = try #require(try staged.publish().first)
        staged.discard()
        #expect(copy != original)
        #expect(copy.pathExtension == "mp3")
        #expect(try Data(contentsOf: original) == Data([1]))
        #expect(try Data(contentsOf: copy) == Data([2]))
    }

    @Test func localRescanReusesUnchangedSnapshotsAndReadsReplacementFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let music = folder.appending(path: "Music")
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder.appending(path: "Database"), schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let bundle = Bundle(for: LocalScanFixture.self)
        let tagged = try #require(bundle.url(forResource: "tagged-complete", withExtension: "mp3"))
        let replacement = try #require(bundle.url(forResource: "sequential-tone", withExtension: "mp3"))
        let missing = music.appending(path: "Removed.mp3")
        let original = music.appending(path: "Replacement.mp3")
        for file in [music.appending(path: "Unchanged.mp3"), original, missing] {
            try FileManager.default.copyItem(at: tagged, to: file)
        }
        let source = Source(id: UUID(), kind: .local, name: "Fixture")
        let resources = PlaybackResources()
        try await library.save(source)
        try await library.scan(source, provider: LocalSource(source: source, importedRoot: music, resources: resources))

        try FileManager.default.removeItem(at: missing)
        try Data(contentsOf: replacement).write(to: original, options: .atomic)
        let provider = LocalSource(source: source, importedRoot: music, resources: resources) { revisions in
            let snapshots = try await library.localScanSnapshots(for: source.id, revisions: revisions)
            #expect(Set(revisions.keys) == ["Replacement.mp3", "Unchanged.mp3"])
            #expect(Set(snapshots.keys) == ["Unchanged.mp3"])
            return snapshots
        }
        try await library.scan(source, provider: provider)
        let tracks = try await library.tracks()
        #expect(tracks.first { $0.reference.remoteID == "Unchanged.mp3" }?.display.title == "合成測試")
        #expect(tracks.first { $0.reference.remoteID == "Replacement.mp3" }?.display.title == "Replacement")
        #expect(tracks.first { $0.reference.remoteID == "Removed.mp3" }?.available == false)
    }

    @Test func deltaUsesCommittedCursorAndOnlyDeletesExplicitMembersOfItsScope() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .plex, name: "Fixture")
        try await library.save(source)

        func track(_ key: String) -> SourceTrackSnapshot {
            .init(reference: SourceItemRef(sourceID: source.id, namespace: "ratingKey", remoteID: key),
                  display: TrackSnapshot(title: key, artists: []), providerRevision: nil, metadataJSON: Data("{}".utf8))
        }

        let removed = track("1")
        let untouched = track("2")
        let otherSection = track("3")
        let inserted = track("4")
        let initialCursor = Data("committed".utf8)
        let intermediateCursor = Data("next page".utf8)
        let finalCursor = Data("final".utf8)
        let firstScope = "section:1"
        let secondScope = "section:2"
        for (scope, tracks) in [(firstScope, [removed, untouched]), (secondScope, [otherSection])] {
            try await library.scan(source, provider: ScanStub { _ in
                .init(items: tracks, explicitDeletions: [], nextCursor: initialCursor, completion: .completeFullScope)
            }, scopeKey: scope)
        }

        await #expect(throws: CancellationError.self) {
            try await library.scan(source, provider: ScanStub { request in
                if request.cursor == intermediateCursor { throw CancellationError() }
                #expect(request.cursor == initialCursor)
                return .init(items: [inserted], explicitDeletions: [], nextCursor: intermediateCursor,
                             completion: .morePages)
            }, scopeKey: firstScope, mode: .delta)
        }
        #expect(try await library.tracks().allSatisfy(\.available))

        try await library.scan(source, provider: ScanStub { request in
            #expect(request.scopeKey == firstScope)
            #expect(request.mode == .delta)
            #expect(request.cursor == initialCursor)
            return .init(items: [], explicitDeletions: [removed.reference, otherSection.reference],
                         nextCursor: finalCursor, completion: .completeDelta)
        }, scopeKey: firstScope, mode: .delta)

        let unavailable = try await library.tracks().filter { !$0.available }
        #expect(unavailable.map(\.reference) == [removed.reference])

        try await library.scan(source, provider: ScanStub { request in
            #expect(request.cursor == finalCursor)
            return .init(items: [], explicitDeletions: [], nextCursor: finalCursor, completion: .completeDelta)
        }, scopeKey: firstScope, mode: .delta)
        #expect(try await library.tracks().filter(\.available).count == 3)
    }

    @Test func failedSectionScanDoesNotReconcileSectionsThatDisappeared() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .plex, name: "Fixture")
        try await library.save(source)

        func scan(scopes: [String], brokenScope: String? = nil) async throws {
            try await library.scan(source, provider: ScanStub(scopes: scopes) { request in
                if request.scopeKey == brokenScope { throw LibraryError.invalidPage }
                let item = SourceTrackSnapshot(reference: SourceItemRef(sourceID: source.id, namespace: "ratingKey",
                                                                         remoteID: request.scopeKey),
                    display: TrackSnapshot(title: request.scopeKey, artists: []), providerRevision: nil,
                    metadataJSON: Data("{}".utf8))
                return .init(items: [item], explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
            })
        }

        try await scan(scopes: ["1", "2"])
        await #expect(throws: LibraryError.self) {
            try await scan(scopes: ["1"], brokenScope: "1")
        }

        func checkAvailability(_ expected: String) throws {
            try library.pool.read { db in
                let actual = try String.fetchOne(db, sql: "SELECT availability FROM source_track WHERE remote_id = '2'")
                #expect(actual == expected)
            }
        }

        try checkAvailability("available")
        try await scan(scopes: ["1"])
        try checkAvailability("suspected_missing")
        try await scan(scopes: ["1"])
        try checkAvailability("missing")
        try await scan(scopes: ["1", "2"])
        try checkAvailability("available")
    }

    @Test func collectionsPreferAvailableRepresentativeTracksAndMatchArtistNamesAccurately() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer { try? library.pool.close() }

        let appleMusic = Source(id: UUID(), kind: .appleMusic, name: "Apple Music")
        try await library.save(appleMusic)
        let first = SourceTrackSnapshot(
            reference: .init(sourceID: appleMusic.id, namespace: "library", remoteID: "i.first"),
            display: .init(title: "First", artists: ["Adele"], album: "21"),
            providerRevision: nil,
            metadataJSON: Data("{}".utf8)
        )
        let second = SourceTrackSnapshot(
            reference: .init(sourceID: appleMusic.id, namespace: "library", remoteID: "i.second"),
            display: .init(title: "Second", artists: ["Adele"], album: "21"),
            providerRevision: nil,
            metadataJSON: Data("{}".utf8)
        )
        try await library.scan(appleMusic, provider: ScanStub { _ in
            .init(items: [first, second], explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
        })
        // Mark the first track as suspected_missing to verify representative track prefers an available track.
        try await library.pool.write { db in
            try db.execute(sql: "UPDATE source_track SET availability = 'suspected_missing' WHERE remote_id = 'i.first'")
        }
        let album = try #require(try await library.collections(.albums, search: "21", offset: 0).first)
        let artist = try #require(try await library.collections(.artists, search: "Adele", offset: 0).first)
        #expect(album.representativeTrack == second.reference)
        #expect(artist.representativeTrack == second.reference)

        #expect(AppleMusicSource.artistNameMatches("A-Lin", target: "a-lin"))
        #expect(AppleMusicSource.artistNameMatches("Beyoncé", target: "Beyonce"))
        #expect(AppleMusicSource.artistNameMatches("Ａ－Ｌｉｎ", target: "A-Lin"))
        #expect(!AppleMusicSource.artistNameMatches("A Great Big World", target: "A Great Big World & Christina Aguilera"))
    }

}

private final class LocalScanFixture: NSObject {}

private struct ScanStub: MusicSourceProvider {
    var scopes = ["library"]
    let page: @Sendable (ScanRequest) async throws -> ScanPage

    func scanScopes() async throws -> [String] { scopes }

    func capabilities(sourceID: UUID) async throws -> ProviderCapabilities { [] }

    func scanPage(_ request: ScanRequest) async throws -> ScanPage { try await page(request) }

    func resolve(_ reference: SourceItemRef, purpose: ResolvePurpose) async throws -> PlaybackPlan {
        throw PlaybackFailure.unavailable(reference: reference)
    }
}
