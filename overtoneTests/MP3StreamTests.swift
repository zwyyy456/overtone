import AVFoundation
import Foundation
import Testing
import Synchronization
import OvertoneCore
@testable import overtone

struct MP3StreamTests {
    @Test func plexDecisionAndStartShareOneSessionPerOffset() async throws {
        var base = URLRequest(url: URL(string: "https://fixture.invalid/music/:/transcode/universal/")!)
        base.setValue("application/json", forHTTPHeaderField: "Accept")
        let plex = PlexMP3(baseRequest: base, trackPath: "/library/metadata/34")

        var previousID: String?
        for offset in [0.0, 9.0] {
            let stream = try await plex.open(at: offset, makeSession: session)
            defer { stream.transport.invalidateAndCancel() }
            let url = try #require(stream.request.url)
            let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            let id = try #require(stream.request.value(forHTTPHeaderField: "X-Plex-Session-Identifier"))
            #expect(id != previousID)
            #expect(url.lastPathComponent == "start.mp3")
            #expect(query.contains(.init(name: "session", value: id)))
            #expect(query.contains(.init(name: "offset", value: String(offset))))
            #expect(stream.request.value(forHTTPHeaderField: "Accept") == "audio/mpeg")
            previousID = id
        }
        let unsupported = PlexMP3(baseRequest: base, trackPath: "/library/metadata/35")
        await #expect(throws: PlaybackFailure.self) { _ = try await unsupported.open(at: 9, makeSession: session) }
    }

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

    @Test(.timeLimit(.minutes(1))) func unrecognizedLiveStreamClosesAtTheFormatProbeLimit() async {
        let ends = Mutex(0)
        let decoder = MP3StreamDecoder(session: session(), end: { ends.withLock { $0 += 1 } })
        await #expect(throws: LibraryError.self) {
            _ = try await decoder.open(request("oversized-id3"), duration: 1.25)
        }
        #expect(ends.withLock { $0 } == 1)
        decoder.cancel()
        #expect(ends.withLock { $0 } == 1)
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
                                     ended: {}, failed: { _, _ in Issue.record("Sequential playback failed") },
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
        if url.lastPathComponent == "decision" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let id = request.value(forHTTPHeaderField: "X-Plex-Session-Identifier")
            let valid = id != nil && query.contains(.init(name: "session", value: id))
                && query.contains(.init(name: "protocol", value: "http"))
                && query.contains(.init(name: "directPlay", value: "0"))
                && query.contains(.init(name: "directStream", value: "0"))
                && request.value(forHTTPHeaderField: "X-Plex-Client-Profile-Name") == "Generic"
                && request.value(forHTTPHeaderField: "X-Plex-Client-Profile-Extra")?.contains("container=mp3") == true
            let mp3 = query.contains(.init(name: "path", value: "/library/metadata/34"))
            let codec = mp3 ? "mp3" : "aac"
            let body = Data("""
                {"MediaContainer":{"Metadata":[{"Media":[{"audioCodec":"\(codec)","container":"\(codec)","Part":[{"decision":"transcode"}]}]}]}}
                """.utf8)
            let response = HTTPURLResponse(url: url, statusCode: valid ? 200 : 400, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let type = url.lastPathComponent == "hls" ? "application/vnd.apple.mpegurl" : "audio/mpeg"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.lastPathComponent == "oversized-id3" {
            // ID3v2 declares a 512 KiB tag. Send only 256 KiB and keep the HTTP stream open.
            var data = Data([0x49, 0x44, 0x33, 4, 0, 0, 0, 32, 0, 0])
            data.append(Data(repeating: 0, count: 256 * 1_024 - data.count))
            client?.urlProtocol(self, didLoad: data)
            return
        }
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
