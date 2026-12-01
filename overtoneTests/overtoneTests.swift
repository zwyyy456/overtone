import AVFoundation
import Foundation
import GRDB
import Synchronization
import Testing
import OvertoneCore
@testable import overtone

struct LibraryTests {
    @MainActor @Test(.timeLimit(.minutes(1)))
    func playbackQueueReopensPausedWithDuplicateEntriesAndSavedOrder() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        #expect(try await library.playbackQueue() == nil)
        let reference = SourceItemRef(sourceID: UUID(), namespace: "path", remoteID: "fixture.flac")
        let display = TrackSnapshot(title: "Fixture", artists: [], duration: 120)
        let first = QueueEntry(reference: reference, display: display)
        let second = QueueEntry(reference: reference, display: display)
        let third = QueueEntry(reference: reference, display: display)
        let coordinator = PlaybackCoordinator(resources: PlaybackResources(), resolve: { reference in
            Issue.record("Checkpointing a paused queue should not resolve audio")
            throw PlaybackFailure.unavailable(reference: reference)
        }, musicSource: { _ in false })
        coordinator.restoreQueue(PlaybackQueueState(entries: [first, second], shuffledOrder: [second.id, first.id],
                                                   currentID: second.id, position: 12, duration: 120, repeatMode: .all))
        coordinator.seek(22)
        coordinator.enqueue(third)
        var changes = coordinator.queueChanges.makeAsyncIterator()
        try await library.savePlaybackQueue(try #require(await changes.next()))
        try library.pool.close()

        let reopened = try Library(directory: folder, schema: schema)
        defer { try? reopened.pool.close() }
        let saved = try #require(try await reopened.playbackQueue())
        let (resolutions, resolutionEvents) = AsyncStream<SourceItemRef>.makeStream()
        defer { resolutionEvents.finish() }
        let player = PlaybackCoordinator(resources: PlaybackResources(), resolve: { reference in
            resolutionEvents.yield(reference)
            throw PlaybackFailure.unavailable(reference: reference)
        }, musicSource: { _ in false })
        player.restoreQueue(saved)
        #expect(player.queue.map(\.id) == [second.id, first.id, third.id])
        #expect(player.current?.id == second.id)
        #expect(player.position == 22)
        #expect(player.intent == .pause)
        #expect(player.phase == .paused)
        #expect(player.repeatMode == .all)
        player.toggleShuffle()
        #expect(player.queue.map(\.id) == [first.id, second.id, third.id])

        player.resume()
        try #require(player.phase == .resolving)
        var requests = resolutions.makeAsyncIterator()
        #expect(await requests.next() == reference)
    }

    @Test func scanCompletionAndPortablePlaylistReferences() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        let source = Source(id: UUID(), kind: .local, name: "Fixture")
        let ref = SourceItemRef(sourceID: source.id, namespace: "file", remoteID: "fixture.wav")
        let item = SourceTrackSnapshot(reference: ref, display: TrackSnapshot(title: "夜曲", artists: ["周杰伦"]),
                                       providerRevision: nil, metadataJSON: Data("{}".utf8))
        try await library.save(source)
        try await library.scan(source, provider: Stub(items: [item]))
        do {
            var updates = library.observeSearchIndex().makeAsyncIterator()
            let batch = try #require(try await updates.next())
            #expect(try await library.enhanceSearchIndex(batch))
        }
        let track = try #require(try await library.tracks(search: "zhoujielun").first)
        #expect(track.reference == ref)
        #expect(try await library.tracks(search: "杰伦").first?.reference == ref)

        try await library.favorite(track, value: true)
        #expect(try await library.tracks(favorites: true).first?.reference == ref)
        try await library.rate(track, 4)
        #expect(try await library.tracks().first?.rating == 4)
        try await library.setText(track, field: .title, change: .set("夜的第七章"))
        try await library.scan(source, provider: Stub(items: [item]))
        #expect(try await library.tracks(search: "夜的").first?.display.title == "夜的第七章")
        try await library.setText(track, field: .title, change: .inherit)
        #expect(try await library.tracks().first?.display.title == "夜曲")
        try await library.createPlaylist("Fixture Playlist")
        let playlist = try #require(try await library.playlists().first)
        try await library.add(track, to: playlist.id)
        try await library.add(track, to: playlist.id)
        let entries = try await library.playlistTracks(playlist.id)
        #expect(entries.count == 2)
        #expect(Set(entries.map(\.id)).count == 2)

        await #expect(throws: CancellationError.self) {
            try await library.scan(source, provider: Stub(items: [], cancelled: true))
        }
        #expect(try await library.tracks().first?.available == true)
        try await library.scan(source, provider: Stub(items: []))
        #expect(try await library.tracks().first?.available == false)

        let file = folder.appending(path: "fixture")
        try Data(repeating: 1, count: 100).write(to: file)
        let replaced = try await commitFixtureDownload(file, reference: ref, library: library, length: 100, etag: "\"one\"")
        #expect(replaced.isEmpty)
        #expect(try await library.downloadedReferences(in: folder) == [ref])
        let removed = try await library.removeDownloads(for: ref)
        #expect(removed == ["fixture"])
        #expect(try await library.downloadedReferences(in: folder).isEmpty)

        try await library.removeItem(try #require(entries.first?.id))
        let remaining = try await library.playlistTracks(playlist.id)
        #expect(remaining.count == 1)
        #expect(remaining.first?.reference == ref)
        #expect(remaining.first?.available == false)
        try await library.removePlaylist(playlist.id)
        #expect(try await library.playlists().isEmpty)
        #expect(try await library.tracks(favorites: true).first?.reference == ref)
        #expect(try await library.tracks(offset: 1).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func searchIndexesHanImmediatelyAndRejectsStalePhoneticResults() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .local, name: "Fixture")
        let reference = SourceItemRef(sourceID: source.id, namespace: "file", remoteID: "one")
        func item(_ ref: SourceItemRef, _ title: String, artist: String) -> SourceTrackSnapshot {
            .init(reference: ref, display: TrackSnapshot(title: title, artists: [artist]),
                  providerRevision: nil, metadataJSON: Data("{}".utf8))
        }
        try await library.save(source)
        try await library.scan(source, provider: Stub(items: [
            item(reference, "夜的第七章", artist: "周杰伦"),
            item(.init(sourceID: source.id, namespace: "file", remoteID: "two"), "第七回，七章歌", artist: "其他艺人"),
            item(.init(sourceID: source.id, namespace: "file", remoteID: "three"), "第七章", artist: "单依纯")
        ]))
        let matches = try await library.tracks(search: "第七章")
        #expect(matches.map(\.display.title) == ["第七章", "夜的第七章"])
        #expect(try await library.tracks(LibraryQuery(scope: .source(source.id), search: "第七章", offset: 1)).map(\.reference) == [reference])
        #expect(try await library.tracks(search: "伦").map(\.reference) == [reference])
        #expect(try await library.tracks(search: "zjl").isEmpty)

        var updates = library.observeSearchIndex().makeAsyncIterator()
        let originalBatch = try #require(try await updates.next())
        let track = try #require(matches.last)
        let stale = try #require(originalBatch.first { $0.uuid == track.id.uuidString })
        try await library.setText(track, field: .artist, change: .set("新艺人"))
        #expect(try await library.enhanceSearchIndex([stale]) == false)

        let currentBatch = try #require(try await updates.next())
        #expect(try await library.enhanceSearchIndex(currentBatch))
        #expect(try await library.tracks(search: "zjl").isEmpty)
        #expect(try await library.tracks(search: "xin yi ren").map(\.reference) == [reference])
        #expect(try await library.tracks(search: "syc").first?.display.artists == ["单依纯"])
        #expect(try await library.tracks(search: "shanyichun").first?.display.artists == ["单依纯"])
    }

    @Test func versionGroupingRetainsSourceSpecificFavoritesAndPlaylistReferences() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let local = Source(id: UUID(), kind: .local, name: "Local")
        let nas = Source(id: UUID(), kind: .webDAV, name: "NAS")
        for (source, namespace) in [(local, "file"), (nas, "path")] {
            try await library.save(source)
            let item = SourceTrackSnapshot(reference: SourceItemRef(sourceID: source.id, namespace: namespace,
                                                                   remoteID: "tone.flac"),
                                           display: TrackSnapshot(title: "Tone", artists: ["Artist"]),
                                           providerRevision: nil, metadataJSON: Data("{}".utf8))
            try await library.scan(source, provider: Stub(items: [item]))
        }
        let anchor = try #require(try await library.tracks(LibraryQuery(scope: .source(local.id))).first)
        let candidate = try #require(try await library.versions(of: anchor).first)
        #expect(anchor.hasVersions)
        #expect(candidate.track.reference.sourceID == nas.id)
        #expect(!candidate.grouped)
        #expect(try await library.tracks(LibraryQuery(scope: .songs)).count == 2)

        try await library.createPlaylist("Versions")
        let playlist = try #require(try await library.playlists().first)
        try await library.add(candidate.track, to: playlist.id)
        try await library.favorite(candidate.track, value: true)
        try await library.setVersionGrouping(candidate.track, with: anchor, grouped: true)
        #expect(try await library.tracks(LibraryQuery(scope: .songs)).map(\.reference) == [anchor.reference])
        #expect(try await library.tracks(LibraryQuery(scope: .songs, search: "Tone")).count == 2)
        #expect(try await library.versions(of: anchor).first?.grouped == true)
        #expect(try await library.tracks(LibraryQuery(scope: .favorites)).map(\.reference) == [candidate.track.reference])
        #expect(try await library.tracks(LibraryQuery(scope: .playlist(playlist.id))).map(\.reference) == [candidate.track.reference])

        try await library.disconnectSource(local.id)
        #expect(try await library.tracks(foldVersions: true).map(\.reference) == [candidate.track.reference])
        try await library.setVersionGrouping(candidate.track, with: anchor, grouped: false)
        #expect(try await library.tracks(foldVersions: true).count == 2)
        #expect(try await library.versions(of: anchor).first?.grouped == false)
        #expect(try await library.playlistTracks(playlist.id).map(\.reference) == [candidate.track.reference])
    }

    @Test func webDAVProbeIsVersionedAndPreservesUserEdits() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        let source = Source(id: UUID(), kind: .webDAV, name: "Fixture NAS", tagMode: .nasLargerBudget)
        let ref = SourceItemRef(sourceID: source.id, namespace: "path", remoteID: "fixture.flac")

        func scan(_ etag: String) async throws {
            let item = SourceTrackSnapshot(reference: ref, display: TrackSnapshot(title: "fixture", artists: []),
                providerRevision: etag, metadataJSON: try JSONEncoder().encode(WebDAVItemMetadata(etag: etag)))
            try await library.scan(source, provider: Stub(items: [item]))
        }
        func result(_ title: String, _ etag: String) throws -> MetadataProbeResult {
            MetadataProbeResult(verifiedFieldsJSON: try JSONEncoder().encode(ProbedTags(title: title, artist: "Album Artist")),
                                contentRevision: etag, completeness: .partial, reason: .budget,
                                payloadBudget: WebDAVTagMode.nas.rawValue)
        }
        let firstTag = "\"v1\""
        let secondTag = "\"v2\""
        try await library.save(source)
        let bound = try #require(try await library.sources().first)
        let bindingRevision = try #require(bound.bindingRevision)
        #expect(bound.tagMode == .nasLargerBudget)
        try await scan(firstTag)
        let pending = try #require(try await library.webDAVProbeCandidates(for: bound, after: 0, budget: .nas).first)
        #expect(try await library.webDAVPlaybackProbeCandidate(for: ref, etag: firstTag,
                                                              bindingRevision: bindingRevision)?.rowID == pending.rowID)
        #expect(try await library.webDAVPlaybackProbeCandidate(for: ref, etag: secondTag, bindingRevision: bindingRevision) == nil)
        let original = try #require(try await library.tracks().first)
        try await library.setText(original, field: .title, change: .set("My title"))
        try await library.apply(result("First Tag", firstTag), to: pending)
        let edited = try #require(try await library.tracks(search: "album").first)
        #expect(edited.display.title == "My title")
        try await library.setText(edited, field: .title, change: .inherit)
        try await scan(firstTag)
        #expect(try await library.tracks().first?.display.title == "First Tag")
        #expect(try await library.webDAVPlaybackProbeCandidate(for: ref, etag: firstTag, bindingRevision: bindingRevision) == nil)
        #expect(try await library.webDAVProbeCandidates(for: bound, after: 0, budget: .nas).isEmpty)
        #expect(try await library.webDAVProbeCandidates(for: bound, after: 0, budget: .nasLargerBudget).first?.etag == firstTag)

        try await scan(secondTag)
        try await library.apply(result("Stale title", firstTag), to: pending)
        #expect(try await library.tracks().first?.display.title == "fixture")
        let staleBinding = try #require(try await library.webDAVProbeCandidates(for: bound, after: 0, budget: .nas).first)
        #expect(staleBinding.etag == secondTag)
        try await library.save(source)
        #expect(try await library.webDAVPlaybackProbeCandidate(for: ref, etag: secondTag, bindingRevision: bindingRevision) == nil)
        #expect(try await library.apply(result("Old Binding", secondTag), to: staleBinding) == false)
        try await library.deferWebDAVProbe(staleBinding)
        #expect(try await library.tracks().first?.display.title == "fixture")
        let rebound = try #require(try await library.sources().first)
        let current = try #require(try await library.webDAVProbeCandidates(for: rebound, after: 0, budget: .nas).first)
        #expect(try await library.apply(result("New Binding", secondTag), to: current))
        #expect(try await library.tracks().first?.display.title == "New Binding")
    }

    @Test func offlineDownloadDiscardsPartialOldVersionBeforeRetrying() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .webDAV, name: "Fixture")
        let reference = SourceItemRef(sourceID: source.id, namespace: "path", remoteID: "fixture.flac")
        try await library.save(source)
        try await library.scan(source, provider: Stub(items: [
            .init(reference: reference, display: TrackSnapshot(title: "Fixture", artists: []),
                  providerRevision: nil, metadataJSON: Data("{}".utf8))
        ]))

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineRevisionFixture.self]
        let request = URLRequest(url: URL(string: "https://fixture.invalid/fixture.flac")!)
        let offline = folder.appending(path: "Offline")
        let resolutions = Mutex(0)
        let origin = try await library.downloadOrigin(for: reference)
        try await OfflineDownload.run(reference: reference, bindingRevision: origin.bindingRevision,
                                      library: library, folder: offline,
                                      session: URLSession(configuration: configuration)) {
            resolutions.withLock { $0 += 1 }
            return request
        }
        #expect(resolutions.withLock { $0 } == 2)
        let cached = try #require(try await library.cachedFile(for: reference, in: offline))
        #expect(try Data(contentsOf: cached) == Data(repeating: 2, count: OfflineRevisionFixture.total))
        #expect(try FileManager.default.contentsOfDirectory(atPath: offline.path) == [cached.lastPathComponent])

        try await library.disconnectSource(source.id)
        #expect(try await library.cachedFile(for: reference, in: offline) == cached)
        #expect(try await library.downloadedReferences(in: offline) == [reference])

        try Data([2]).write(to: cached)
        #expect(try await library.cachedFile(for: reference, in: offline) == nil)
        #expect(try await library.downloadedReferences(in: offline).isEmpty)
        try FileManager.default.removeItem(at: cached)
        #expect(try await library.cachedFile(for: reference, in: offline) == nil)
        try Data([0]).write(to: offline.appending(path: "unfinished.partial"))
        try await library.reconcileOfflineFiles(in: offline)
        #expect(try FileManager.default.contentsOfDirectory(atPath: offline.path).isEmpty)
        #expect(try await library.removeDownloads(for: reference).isEmpty)
    }

    @Test func retryingAnIdenticalOfflineRevisionRemovesTheTruncatedCopy() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .webDAV, name: "Fixture")
        let reference = SourceItemRef(sourceID: source.id, namespace: "path", remoteID: "stable.flac")
        try await library.save(source)
        try await library.scan(source, provider: Stub(items: [
            .init(reference: reference, display: .init(title: "Fixture", artists: []), providerRevision: nil,
                  metadataJSON: Data("{}".utf8))
        ]))
        let offline = folder.appending(component: "Offline")
        let binding = try await library.downloadOrigin(for: reference).bindingRevision
        let request = URLRequest(url: URL(string: "https://fixture.invalid/stable.flac")!)
        func download() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [OfflineRevisionFixture.self]
            try await OfflineDownload.run(reference: reference, bindingRevision: binding, library: library,
                                          folder: offline, session: URLSession(configuration: config)) { request }
        }
        try await download()
        let truncated = try #require(try await library.cachedFile(for: reference, in: offline))
        try Data([2]).write(to: truncated)
        #expect(try await library.cachedFile(for: reference, in: offline) == nil)

        try await download()
        let replacement = try #require(try await library.cachedFile(for: reference, in: offline))
        #expect(try Data(contentsOf: replacement) == Data(repeating: 2, count: OfflineRevisionFixture.total))
        #expect(try FileManager.default.contentsOfDirectory(atPath: offline.path) == [replacement.lastPathComponent])
    }

    @Test func newerScanRejectsAnOlderDownloadCommitAndPreservesTheNewCache() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .webDAV, name: "Fixture")
        let reference = SourceItemRef(sourceID: source.id, namespace: "path", remoteID: "fixture.flac")
        try await library.save(source)

        func scan(_ etag: String) async throws {
            try await library.scan(source, provider: Stub(items: [
                .init(reference: reference, display: TrackSnapshot(title: "Fixture", artists: []), providerRevision: etag,
                      metadataJSON: try JSONEncoder().encode(WebDAVItemMetadata(etag: etag)))
            ]))
        }
        let first = folder.appending(path: "first")
        let second = folder.appending(path: "second")
        try Data([1, 1]).write(to: first)
        try Data([2, 2]).write(to: second)
        try await scan("\"one\"")
        let original = try await library.downloadOrigin(for: reference)
        _ = try await commitFixtureDownload(first, reference: reference, library: library, length: 2,
                                            etag: "\"one\"", observed: original)
        try await scan("\"two\"")
        let replaced = try await commitFixtureDownload(second, reference: reference, library: library, length: 2,
                                                       etag: "\"two\"", observed: original)
        #expect(replaced == [first.lastPathComponent])
        await #expect(throws: PlaybackFailure.self) {
            try await commitFixtureDownload(first, reference: reference, library: library, length: 2,
                                            etag: "\"one\"", observed: original)
        }
        #expect(try await library.cachedFile(for: reference, in: folder) == second)
    }

    @Test func changedPlexPartInvalidatesOldBytesEvenWhenTheETagIsReused() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        defer {
            try? library.pool.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let source = Source(id: UUID(), kind: .plex, name: "Fixture")
        let reference = SourceItemRef(sourceID: source.id, namespace: "ratingKey", remoteID: "7")
        let etag = "\"same\""
        try await library.save(source)

        func scan(partKey: String, updatedAt: Int64) async throws {
            let revision = try #require(PlexSource.mediaRevision(partKey: partKey, size: 1, updatedAt: updatedAt))
            try await library.scan(source, provider: Stub(items: [
                SourceTrackSnapshot(reference: reference, display: TrackSnapshot(title: "Fixture", artists: []),
                    providerRevision: revision, metadataJSON: try JSONEncoder().encode(["plexRevision": revision]))
            ]))
        }

        try await scan(partKey: "/library/parts/12/1000/file.flac?download=1", updatedAt: 10)
        let firstOrigin = try await library.downloadOrigin(for: reference)
        let old = folder.appending(component: "old")
        try Data([1]).write(to: old)
        _ = try await commitFixtureDownload(old, reference: reference, library: library, length: 1, etag: etag,
                                            observed: firstOrigin)
        try await scan(partKey: "/library/parts/12/1000/renamed.flac", updatedAt: 11)
        #expect(try await library.cachedFile(for: reference, in: folder) == old)

        let interrupted = folder.appending(component: "interrupted")
        let working = interrupted.appendingPathExtension("partial")
        try Data([1]).write(to: working)
        try #require(try await library.stageDownload(for: reference, working: working, destination: interrupted,
                                                      length: 1, etag: "\"older-request\"", observed: firstOrigin))
        try await scan(partKey: "/library/parts/12/1001/file.flac", updatedAt: 11)
        #expect(try await library.cachedFile(for: reference, in: folder) == nil)
        try FileManager.default.moveItem(at: working, to: interrupted)
        await #expect(throws: PlaybackFailure.self) { try await library.finishDownload(interrupted) }

        let current = folder.appending(component: "current")
        try Data([2]).write(to: current)
        let currentOrigin = try await library.downloadOrigin(for: reference)
        _ = try await commitFixtureDownload(current, reference: reference, library: library, length: 1, etag: etag,
                                            observed: currentOrigin)
        #expect(try await library.cachedFile(for: reference, in: folder) == current)
    }

    @Test func restartRecoversOnlyVerifiedRenamesWithCurrentVersions() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let offline = folder.appending(path: "Offline")
        try FileManager.default.createDirectory(at: offline, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        let source = Source(id: UUID(), kind: .webDAV, name: "Fixture")
        let renamed = SourceItemRef(sourceID: source.id, namespace: "path", remoteID: "renamed.flac")
        let unrenamed = SourceItemRef(sourceID: source.id, namespace: "path", remoteID: "unrenamed.flac")
        let superseded = SourceItemRef(sourceID: source.id, namespace: "path", remoteID: "superseded.flac")
        let complete = offline.appending(component: "renamed")
        let body = Data([1, 2, 3])
        let etag = "\"fixture\""
        try await library.save(source)
        func scan(supersededTag: String) async throws {
            try await library.scan(source, provider: Stub(items: [renamed, unrenamed, superseded].map { reference in
                let tag = reference == superseded ? supersededTag : etag
                return SourceTrackSnapshot(reference: reference, display: TrackSnapshot(title: reference.remoteID, artists: []),
                    providerRevision: tag, metadataJSON: try JSONEncoder().encode(WebDAVItemMetadata(etag: tag)))
            }))
        }
        try await scan(supersededTag: etag)
        for (reference, path) in [(renamed, complete), (unrenamed, offline.appending(component: "unrenamed")),
                                  (superseded, offline.appending(component: "superseded"))] {
            let working = path.appendingPathExtension("partial")
            try body.write(to: working)
            let origin = try await library.downloadOrigin(for: reference)
            try #require(try await library.stageDownload(for: reference, working: working, destination: path,
                                                         length: 3, etag: etag, observed: origin))
            if reference != unrenamed { try FileManager.default.moveItem(at: working, to: path) }
        }
        try await scan(supersededTag: "\"newer\"")
        #expect(try await library.downloadedReferences(in: offline).isEmpty)
        try library.pool.close()

        let reopened = try Library(directory: folder, schema: schema)
        defer { try? reopened.pool.close() }
        try await reopened.reconcileOfflineFiles(in: offline)
        #expect(try await reopened.downloadedReferences(in: offline) == [renamed])
        #expect(try Data(contentsOf: complete) == body)
        #expect(try FileManager.default.contentsOfDirectory(atPath: offline.path) == [complete.lastPathComponent])
    }

    @Test func reconnectRejectsOldDownloadsBeforeAndAfterRename() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let offline = folder.appending(component: "Offline")
        try FileManager.default.createDirectory(at: offline, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        let source = Source(id: UUID(), kind: .webDAV, name: "Fixture",
                            endpoint: URL(string: "https://old.invalid/"))
        let renamed = SourceItemRef(sourceID: source.id, namespace: "path", remoteID: "renamed.flac")
        let unfinished = SourceItemRef(sourceID: source.id, namespace: "path", remoteID: "unfinished.flac")
        try await library.save(source)
        try await library.scan(source, provider: Stub(items: [renamed, unfinished].map {
            .init(reference: $0, display: TrackSnapshot(title: $0.remoteID, artists: []), providerRevision: nil,
                  metadataJSON: Data("{}".utf8))
        }))
        let renamedOrigin = try await library.downloadOrigin(for: renamed)
        let unfinishedOrigin = try await library.downloadOrigin(for: unfinished)
        let complete = offline.appending(component: "renamed")
        let working = complete.appendingPathExtension("partial")
        let unfinishedFile = offline.appending(component: "unfinished.partial")
        try Data([1]).write(to: working)
        try Data([2]).write(to: unfinishedFile)
        try #require(try await library.stageDownload(for: renamed, working: working, destination: complete,
                                                     length: 1, etag: "\"same\"", observed: renamedOrigin))
        try FileManager.default.moveItem(at: working, to: complete)

        var reconnected = source
        reconnected.endpoint = URL(string: "https://new.invalid/")
        try await library.save(reconnected)
        await #expect(throws: CancellationError.self) {
            try await OfflineDownload.run(reference: unfinished, bindingRevision: unfinishedOrigin.bindingRevision,
                                          library: library, folder: offline) {
                Issue.record("An obsolete binding should not resolve a download request")
                throw LibraryError.invalidResponse
            }
        }
        await #expect(throws: PlaybackFailure.self) {
            try await library.stageDownload(for: unfinished, working: unfinishedFile,
                                            destination: offline.appending(component: "unfinished"),
                                            length: 1, etag: "\"same\"", observed: unfinishedOrigin)
        }
        await #expect(throws: PlaybackFailure.self) { try await library.finishDownload(complete) }
        try library.pool.close()

        let reopened = try Library(directory: folder, schema: schema)
        defer { try? reopened.pool.close() }
        try await reopened.reconcileOfflineFiles(in: offline)
        #expect(try await reopened.downloadedReferences(in: offline).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: offline.path).isEmpty)
    }

    @Test func decoderSeekPreservesFramesAndShortTail() async throws {
        let folder = FileManager.default.temporaryDirectory
        let url = folder.appending(path: UUID().uuidString).appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_173))
        buffer.frameLength = 22_173
        let channel = try #require(buffer.floatChannelData?.pointee)
        for frame in 0..<Int(buffer.frameLength) { channel[frame] = frame < 11_025 ? 0.125 : 0.5 }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            file.close()
        }

        let decoder = try FileDecoder(bytes: LocalBytes(url: url, root: folder))
        defer { decoder.cancel() }
        let input = try await decoder.open(at: 0.25)
        #expect(input.sampleRate == 44_100)
        let decoded = try #require(try await decoder.next())
        #expect(decoded.frameLength == 11_148)
        #expect(decoded.floatChannelData?.pointee[0] == 0.5)
        #expect(try await decoder.next() == nil)
    }
}

private func commitFixtureDownload(_ destination: URL, reference: SourceItemRef, library: Library,
                                   length: Int64, etag: String, observed: Library.DownloadOrigin? = nil) async throws -> [String] {
    let origin: Library.DownloadOrigin
    if let observed { origin = observed }
    else { origin = try await library.downloadOrigin(for: reference) }
    let working = destination.appendingPathExtension("partial")
    try FileManager.default.copyItem(at: destination, to: working)
    defer { try? FileManager.default.removeItem(at: working) }
    try #require(try await library.stageDownload(for: reference, working: working, destination: destination,
                                                 length: length, etag: etag, observed: origin))
    return try await library.finishDownload(destination)
}

private struct Stub: MusicSourceProvider {
    let items: [SourceTrackSnapshot]
    var cancelled = false

    func capabilities(sourceID: UUID) async throws -> ProviderCapabilities { [.authoritativeFullScan] }

    func scanPage(_ request: ScanRequest) async throws -> ScanPage {
        if cancelled { throw CancellationError() }
        return ScanPage(items: items, explicitDeletions: [], nextCursor: nil, completion: .completeFullScope)
    }

    func resolve(_ reference: SourceItemRef, purpose: ResolvePurpose) async throws -> PlaybackPlan {
        throw PlaybackFailure.unavailable(reference: reference)
    }
}

private final class OfflineRevisionFixture: URLProtocol, @unchecked Sendable {
    static let total = 524_291
    private static let firstRangeCount = Mutex(0)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let ifRange = request.value(forHTTPHeaderField: "If-Range")
        let range = request.value(forHTTPHeaderField: "Range")
        var data = Data()
        let status: Int
        let headers: [String: String]
        if range == "bytes=0-524287", ifRange == nil {
            let revision = url.lastPathComponent == "stable.flac" ? 2 : Self.firstRangeCount.withLock { count in
                count += 1
                return count
            }
            status = 206
            headers = ["Content-Range": "bytes 0-524287/\(Self.total)", "ETag": "\"v\(revision)\""]
            data = Data(repeating: UInt8(revision), count: 524_288)
        } else if range == "bytes=524288-524290", ifRange == "\"v1\"" {
            status = 412
            headers = [:]
        } else if range == "bytes=524288-524290", ifRange == "\"v2\"" {
            status = 206
            headers = ["Content-Range": "bytes 524288-524290/\(Self.total)", "ETag": "\"v2\""]
            data = Data(repeating: 2, count: 3)
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
