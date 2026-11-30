import AVFoundation
import Foundation
import Testing
import Synchronization
@testable import overtone

struct MP3StreamTests {
    @Test func decodesSequentialMP3ThroughEndOfStream() async throws {
        let decoder = MP3StreamDecoder(session: session(), end: {})
        defer { decoder.cancel() }
        let format = try await decoder.open(request("mp3"), duration: 1.25)
        #expect(format.sampleRate == 48_000)
        #expect(format.channels == 1)
        #expect(format.duration == 1.25)

        var frames = 0
        var peak: Float = 0
        while let buffer = try await decoder.next() {
            let samples = try #require(buffer.floatChannelData?[0])
            peak = max(peak, (0..<Int(buffer.frameLength)).map { abs(samples[$0]) }.max() ?? 0)
            frames += Int(buffer.frameLength)
        }
        #expect(frames == 54 * 1_152)
        #expect(peak > 0.05)
    }

    @Test func rejectsPlaylistAndNonMP3Body() async throws {
        for scenario in ["hls", "wrong-body"] {
            let decoder = MP3StreamDecoder(session: session(), end: {})
            defer { decoder.cancel() }
            await #expect(throws: LibraryError.self) {
                _ = try await decoder.open(request(scenario), duration: 1.25)
            }
        }
    }

    @MainActor @Test func nativeRestartsSequentialPlaybackAtTheNewOffset() async throws {
        let offsets = Mutex<[Double]>([])
        let endedOffsets = Mutex<[Double]>([])
        let resource = PlaybackResources.Resource.sequentialMP3(.init(duration: 1.25) { offset in
            offsets.withLock { $0.append(offset) }
            return .init(transport: session(), request: request("mp3")) {
                endedOffsets.withLock { $0.append(offset) }
            }
        })
        let resources = PlaybackResources()
        let reference = SourceItemRef(sourceID: UUID(), namespace: "ratingKey", remoteID: "1")
        guard case let .native(descriptor) = await resources.register(resource, reference: reference),
              let resource = await resources.take(descriptor.resourceHandle) else {
            Issue.record("Expected a Native asset")
            return
        }
        #expect(descriptor.transport == .sequentialTranscode)
        #expect(descriptor.representationKey == "plex-mp3")

        let engine = AVAudioEngine()
        let native = NativePlayback(engine: engine)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        defer { native.stop() }

        for (generation, offset) in [0.0, 0.5].enumerated() {
            try await native.prepare(resource, entryID: UUID(), at: offset, generation: UInt64(generation + 1),
                                     ended: {}, failed: { _ in Issue.record("Sequential playback failed") },
                                     buffering: { _ in }, advanced: { _ in Issue.record("Unexpected lookahead") })
            #expect(native.position == offset)
            #expect(!native.supportsLookahead)
            try native.play()
            let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
            var peak: Float = 0
            for _ in 0..<5 {
                #expect(try engine.renderOffline(512, to: output) == .success)
                let samples = try #require(output.floatChannelData?[0])
                peak = max(peak, (0..<Int(output.frameLength)).map { abs(samples[$0]) }.max() ?? 0)
            }
            #expect(peak > 0.02)
        }
        native.stop()
        #expect(offsets.withLock { $0 } == [0, 0.5])
        #expect(endedOffsets.withLock { $0 } == [0, 0.5])
    }

    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MP3Fixture.self]
        return URLSession(configuration: configuration)
    }

    private func request(_ scenario: String) -> URLRequest {
        URLRequest(url: URL(string: "https://fixture.invalid/\(scenario)")!)
    }
}

private final class MP3Fixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let type = url.lastPathComponent == "hls" ? "application/vnd.apple.mpegurl" : "audio/mpeg"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        do {
            let data: Data
            if url.lastPathComponent == "mp3" {
                let file = Bundle(for: Self.self).url(forResource: "sequential-tone", withExtension: "mp3")!
                data = try Data(contentsOf: file)
            } else {
                data = Data("#EXTM3U\n".utf8)
            }
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
