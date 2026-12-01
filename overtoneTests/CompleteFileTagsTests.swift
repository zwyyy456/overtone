import Foundation
import OvertoneCore
import Testing
@testable import overtone

struct CompleteFileTagsTests {
    @Test func readsLocalIndexAndEmbeddedMediaFromAnExtensionlessCompleteCache() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = try #require(Bundle(for: FixtureBundle.self).url(forResource: "tagged-complete", withExtension: "mp3"))
        let local = folder.appending(path: "test.mp3")
        try FileManager.default.copyItem(at: fixture, to: local)

        let source = Source(id: UUID(), kind: .local, name: "Fixture")
        let provider = LocalSource(source: source, importedRoot: folder, resources: PlaybackResources())
        let page = try await provider.scanPage(.init(sourceID: source.id, scopeKey: "library", mode: .full,
                                                     cursor: nil, limit: 10))
        let metadata = try #require(page.items.first?.display)
        #expect(metadata.title == "合成測試")
        #expect(metadata.artists == ["測試藝人"])
        #expect(metadata.album == "測試專輯")
        #expect((metadata.duration ?? 0) > 0.45)

        let cached = folder.appending(path: UUID().uuidString)
        try FileManager.default.copyItem(at: fixture, to: cached)
        let file = TrackFile(url: cached, root: folder)
        #expect(try await file.embeddedLyrics() == "第一行歌詞")
        let artworkFolder = folder.appending(path: "Artwork")
        let artworkStore = ArtworkStore(directory: artworkFolder)
        let artwork = try #require(try await artworkStore.storeEmbedded(from: file, pixels: 160))
        let thumbnail = artworkFolder.appending(component: artwork.thumbnailName(at: 160))
        #expect(try Data(contentsOf: thumbnail).prefix(8) == Data([137, 80, 78, 71, 13, 10, 26, 10]))
        let decoder = try FileDecoder(bytes: LocalBytes(url: cached, root: folder))
        defer { decoder.cancel() }
        let format = try await decoder.open(at: 0)
        #expect(format.loudness?.track?.decibels == -3)

        let untagged = try #require(Bundle(for: FixtureBundle.self).url(forResource: "sequential-tone", withExtension: "mp3"))
        let untaggedCache = folder.appending(path: UUID().uuidString)
        try FileManager.default.copyItem(at: untagged, to: untaggedCache)
        let untaggedFile = TrackFile(url: untaggedCache, root: folder)
        #expect(try await untaggedFile.embeddedLyrics() == nil)
        #expect(try await artworkStore.storeEmbedded(from: untaggedFile, pixels: 160) == nil)
    }
}

private final class FixtureBundle: NSObject {}
