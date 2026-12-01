import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import OvertoneCore
@testable import overtone

struct TrackPresentationTests {
    @Test func parsesLRCOffsetsMultipleTimestampsAndUntimedLyrics() {
        let timed = TrackLyrics.parse("""
            [ar:Fixture]
            [00:03.25][00:10.00] Chorus
            [00:01.00] Verse
            [offset:+250]
            """)
        #expect(timed == .synchronized([
            .init(time: 0.75, text: "Verse"),
            .init(time: 3.0, text: "Chorus"),
            .init(time: 9.75, text: "Chorus")
        ]))
        #expect(TrackLyrics.parse("[ti:Fixture]\n[Verse]\nA line") == .plain("[Verse]\nA line"))
        #expect(TrackLyrics.parse("[ti:Fixture]") == .notFound)
    }

    @Test func lyricLookupKeepsInstrumentalAndRejectsAnotherEdition() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LyricsFixture.self]
        let service = LyricsService(session: URLSession(configuration: configuration))
        let same = TrackSnapshot(title: "Fixture", artists: ["Sample Artist"], album: "Sample Record", duration: 180)
        let other = TrackSnapshot(title: "Fixture", artists: ["Sample Artist"], album: "Live Record", duration: 180)
        #expect(try await service.lookup(same) == .instrumental)
        #expect(try await service.lookup(other) == .notFound)
    }

    @Test func waveformUsesPeakAcrossChannelsAndKeepsTheTail() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "fixture.caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_000))
        let channels = try #require(pcm.floatChannelData)
        pcm.frameLength = 1_000
        for frame in 0..<1_000 {
            channels[0][frame] = 0.125
            channels[1][frame] = frame < 500 ? 0.25 : -0.75
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: pcm)
        file.close()

        let result = try #require(try await TrackWaveform.analyze(TrackFile(url: url, root: folder)))
        #expect(result.kind == .pcmPeak)
        #expect(result.values.count == 180)
        #expect(result.values[80] == 0.25)
        #expect(result.values[100] == 0.75)
        #expect(result.values.last == 0.75)
        let remote = TrackWaveform(kind: .loudnessDecibels, values: [-72, -30, 0])
        #expect(remote.barHeights == [0, 0.5, 1])
    }

    @Test func artworkKeepsOneOriginalAndCreatesSizeSpecificThumbnails() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let graphics = try #require(CGContext(data: nil, width: 640, height: 320, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        graphics.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        graphics.fill(CGRect(x: 0, y: 0, width: 640, height: 320))
        let image = try #require(graphics.makeImage())
        let png = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, nil)
        try #require(CGImageDestinationFinalize(writer))

        let artworkStore = ArtworkStore(directory: folder)
        let saved = try #require(try await artworkStore.store(png as Data, pixels: 320))
        let repeated = try #require(try await artworkStore.store(png as Data, pixels: 320))
        #expect(saved.hash == repeated.hash)
        #expect(saved.tint?.red == 1)
        #expect(saved.tint?.green == 0)
        try FileManager.default.removeItem(at: folder.appending(component: saved.thumbnailName(at: 320)))
        let rebuilt = try #require(try await artworkStore.store(png as Data, pixels: 320))
        #expect(rebuilt.hash == saved.hash)
        #expect(rebuilt.tint?.red == saved.tint?.red)
        for pixels in [160, 320] {
            let url = folder.appending(component: saved.thumbnailName(at: pixels))
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let thumbnail = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(thumbnail.width == pixels)
            #expect(thumbnail.height == pixels / 2)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 3)
    }

    @Test func derivedMediaIsScopedToTheSourceRevisionAndExpiresMisses() async throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let schema = try #require(Bundle.main.url(forResource: "schema", withExtension: "sql"))
        let library = try Library(directory: folder, schema: schema)
        let key = SourceItemRef(sourceID: UUID(), namespace: "path", remoteID: "sample")
        let original = try DerivedMediaIdentity(reference: key, revision: "old")
        let updated = try DerivedMediaIdentity(reference: key, revision: "new")
        try await library.saveDerived(TrackLyrics.instrumental, identity: original, kind: .lyrics)
        #expect(try await library.derived(TrackLyrics.self, identity: original, kind: .lyrics) == .instrumental)
        #expect(try await library.derived(TrackLyrics.self, identity: updated, kind: .lyrics) == nil)
        try await library.saveDerived(TrackLyrics.notFound, identity: updated, kind: .lyrics, negativeFor: 0)
        #expect(try await library.derived(TrackLyrics.self, identity: updated, kind: .lyrics) == nil)
    }

    private func tempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

private final class LyricsFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              url.path == "/api/get",
              query.contains(URLQueryItem(name: "track_name", value: "Fixture")),
              query.contains(URLQueryItem(name: "duration", value: "180.0")) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body = Data("""
            {"trackName":"Fixture","artistName":"Sample Artist","albumName":"Sample Record",
             "duration":180,"instrumental":true,"plainLyrics":null,"syncedLyrics":null}
            """.utf8)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
