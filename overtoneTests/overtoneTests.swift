import AVFoundation
import Foundation
import GRDB
import Synchronization
import Testing
@testable import overtone

struct LibraryTests {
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

        let replaced = try await library.recordDownload(for: ref, path: "fixture", length: 100, etag: "\"one\"")
        #expect(replaced == nil)
        #expect(try await library.downloadedReferences() == [ref])
        let removed = try await library.removeDownloads(for: ref)
        #expect(removed == ["fixture"])
        #expect(try await library.downloadedReferences().isEmpty)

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
        let anchor = try #require(try await library.tracks(source: local.id).first)
        let candidate = try #require(try await library.versions(of: anchor).first)
        #expect(anchor.hasVersions)
        #expect(candidate.track.reference.sourceID == nas.id)
        #expect(!candidate.grouped)
        #expect(try await library.tracks(foldVersions: true).count == 2)

        try await library.createPlaylist("Versions")
        let playlist = try #require(try await library.playlists().first)
        try await library.add(candidate.track, to: playlist.id)
        try await library.favorite(candidate.track, value: true)
        try await library.setVersionGrouping(candidate.track, with: anchor, grouped: true)
        #expect(try await library.tracks(foldVersions: true).map(\.reference) == [anchor.reference])
        #expect(try await library.tracks(search: "Tone").count == 2)
        #expect(try await library.versions(of: anchor).first?.grouped == true)
        #expect(try await library.tracks(favorites: true).map(\.reference) == [candidate.track.reference])
        #expect(try await library.playlistTracks(playlist.id).map(\.reference) == [candidate.track.reference])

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
        #expect(try await library.sources().first?.tagMode == .nasLargerBudget)
        try await scan(firstTag)
        let pending = try #require(try await library.webDAVProbeCandidates(for: source.id, after: 0, budget: .nas).first)
        #expect(try await library.webDAVPlaybackProbeCandidate(for: ref, etag: firstTag)?.rowID == pending.rowID)
        #expect(try await library.webDAVPlaybackProbeCandidate(for: ref, etag: secondTag) == nil)
        let original = try #require(try await library.tracks().first)
        try await library.setText(original, field: .title, change: .set("My title"))
        try await library.apply(result("First Tag", firstTag), to: pending)
        let edited = try #require(try await library.tracks(search: "album").first)
        #expect(edited.display.title == "My title")
        try await library.setText(edited, field: .title, change: .inherit)
        try await scan(firstTag)
        #expect(try await library.tracks().first?.display.title == "First Tag")
        #expect(try await library.webDAVPlaybackProbeCandidate(for: ref, etag: firstTag) == nil)
        #expect(try await library.webDAVProbeCandidates(for: source.id, after: 0, budget: .nas).isEmpty)
        #expect(try await library.webDAVProbeCandidates(for: source.id, after: 0, budget: .nasLargerBudget).first?.etag == firstTag)

        try await scan(secondTag)
        try await library.apply(result("Stale title", firstTag), to: pending)
        #expect(try await library.tracks().first?.display.title == "fixture")
        #expect(try await library.webDAVProbeCandidates(for: source.id, after: 0, budget: .nas).first?.etag == secondTag)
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
        try await OfflineDownload.run(request, reference: reference, library: library, folder: offline,
                                      session: URLSession(configuration: configuration))
        let cached = try #require(try await library.cachedFile(for: reference, in: offline))
        #expect(try Data(contentsOf: cached) == Data(repeating: 2, count: OfflineRevisionFixture.total))
        #expect(try FileManager.default.contentsOfDirectory(atPath: offline.path) == [cached.lastPathComponent])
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
            let revision = Self.firstRangeCount.withLock { count in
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
