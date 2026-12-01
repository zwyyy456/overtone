import AVFoundation
import Foundation
import Testing
import OvertoneCore
@testable import overtone

struct OpusPlaybackTests {
    // The Opus fixtures are FFmpeg libopus encodes of 440 Hz mono and 660 Hz stereo tones
    // at 48 kHz, trimmed with atrim=end_sample to 26,483 and 11,157 source frames.
    // header-gain reuses the mono packets with +3 dB in OpusHead and a recalculated page CRC.
    @Test func opusDecodesItsExactTrimmedLengthAndSeeksIn48kFrames() async throws {
        let file = try fixture("trimmed", "opus")
        let decoder = try FileDecoder(bytes: LocalBytes(url: file, root: file.deletingLastPathComponent()))
        defer { decoder.cancel() }
        let format = try await decoder.open(at: 0)
        #expect(format.codec == "Opus")
        #expect(format.metadata?.title == "Fixture Tone")
        #expect(format.sampleRate == 48_000)
        #expect(format.channels == 1)
        #expect(format.duration == Double(26_483) / 48_000)
        #expect(try await decoder.next()?.frameLength == 24_000)
        #expect(try await decoder.next()?.frameLength == 2_483)
        #expect(try await decoder.next() == nil)

        let resampled = try FileDecoder(bytes: LocalBytes(url: file, root: file.deletingLastPathComponent()))
        defer { resampled.cancel() }
        let seek = try await resampled.open(at: 0.125, processingSampleRate: 44_100)
        #expect(seek.sampleRate == 44_100)
        #expect(seek.duration == format.duration)
        #expect(try await resampled.next()?.frameLength == AVAudioFrameCount((Double(26_483 - 6_000) * 44_100 / 48_000).rounded()))
        #expect(try await resampled.next() == nil)

        let full = try FileDecoder(bytes: LocalBytes(url: file, root: file.deletingLastPathComponent()))
        defer { full.cancel() }
        _ = try await full.open(at: 0, processingSampleRate: 44_100)
        #expect(try await full.next()?.frameLength == 22_050)
        #expect(try await full.next()?.frameLength == 2_281)
        #expect(try await full.next() == nil)
    }

    @Test func localScanIndexesOpusTagsAndUsesTheNativeRoute() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "tone.opus")
        try FileManager.default.copyItem(at: fixture("trimmed", "opus"), to: file)
        let source = Source(id: UUID(), kind: .local, name: "Fixture")
        let resources = PlaybackResources()
        let provider = LocalSource(source: source, importedRoot: folder, resources: resources)
        let request = ScanRequest(sourceID: source.id, scopeKey: "library", mode: .full, cursor: nil, limit: 16)
        let page = try await provider.scanPage(request)
        let entry = try #require(page.items.first)
        #expect(page.items.count == 1)
        #expect(entry.reference.remoteID == "tone.opus")
        #expect(entry.display.title == "Fixture Tone")
        #expect(entry.display.duration == Double(26_483) / 48_000)
        let plan = try await provider.resolve(entry.reference, purpose: .playback)
        guard case let .native(native) = plan,
              case let .local(url, _) = await resources.take(native.resourceHandle) else {
            Issue.record("Expected the native file route")
            return
        }
        #expect(url.path == file.path)
    }

    @Test func chainedMonoAndStereoRetainFramesAndUseOnlyAnAgreedGain() async throws {
        let first = try fixture("trimmed", "opus")
        let second = try fixture("stereo-tail", "opus")
        let joined = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appendingPathExtension("opus")
        defer { try? FileManager.default.removeItem(at: joined) }
        try (Data(contentsOf: first) + Data(contentsOf: second)).write(to: joined)
        let decoder = try FileDecoder(bytes: LocalBytes(url: joined, root: joined.deletingLastPathComponent()))
        defer { decoder.cancel() }
        let format = try await decoder.open(at: 0)
        #expect(format.channels == 2)
        #expect(format.loudness?.track == nil)
        #expect(format.loudness?.album?.decibels == -1)
        #expect(try await decoder.next()?.frameLength == 24_000)
        #expect(try await decoder.next()?.frameLength == 13_640)
        #expect(try await decoder.next() == nil)
    }

    @MainActor @Test func headerAndOptionalR128GainEachApplyOnceAtPlayback() async throws {
        let original = try fixture("trimmed", "opus")
        let withHeader = try fixture("header-gain", "opus")
        let baseline = try await rms(original, mode: .off)
        let header = try await rms(withHeader, mode: .off)
        let track = try await rms(withHeader, mode: .track)
        let album = try await rms(withHeader, mode: .album)
        try #require(baseline > 0)
        #expect(abs(20 * log10(header / baseline) - 3) < 0.01)
        #expect(abs(20 * log10(track / header) - 2) < 0.01)
        #expect(abs(20 * log10(album / header) + 1) < 0.01)
    }

    @Test func completeFLACUsesReplayGainAndItsTaggedSamplePeak() async throws {
        let file = try fixture("replaygain", "flac")
        let decoder = try FileDecoder(bytes: LocalBytes(url: file, root: file.deletingLastPathComponent()))
        defer { decoder.cancel() }
        let format = try await decoder.open(at: 0)
        let loudness = try #require(format.loudness)
        #expect(loudness.reference == .replayGain)
        #expect(loudness.track?.decibels == 6)
        #expect(loudness.track?.peakUnit == .linearSample)
        #expect(loudness.track?.peak == 0.75)
        #expect(abs(loudness.multiplier(for: .track) - Float(1 / 0.75)) < 0.000_01)
        #expect(abs(loudness.multiplier(for: .album) - Float(pow(10, -3.0 / 20))) < 0.000_01)
        #expect(loudness.multiplier(for: .off) == 1)
    }

    private func fixture(_ name: String, _ fileExtension: String) throws -> URL {
        let bundle = Bundle(for: FixtureAnchor.self)
        return try #require(bundle.url(forResource: name, withExtension: fileExtension, subdirectory: "Fixtures")
            ?? bundle.url(forResource: name, withExtension: fileExtension))
    }

    @MainActor private func rms(_ url: URL, mode: LoudnessMode) async throws -> Double {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let engine = AVAudioEngine()
        let playback = NativePlayback(engine: engine)
        playback.loudnessMode = mode
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        defer { playback.stop() }
        try await playback.prepare(.local(url, root: url.deletingLastPathComponent()), entryID: UUID(),
            at: 0, generation: 1, ended: {}, failed: { _, _ in Issue.record("Unexpected decoder failure") },
            buffering: { _ in }, advanced: { _ in })
        try playback.play()
        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        var energy: Double = 0
        for _ in 0..<8 {
            try #require(try engine.renderOffline(512, to: output) == .success)
            let samples = try #require(output.floatChannelData?.pointee)
            for index in 0..<Int(output.frameLength) {
                let sample = Double(samples[index])
                energy += sample * sample
            }
        }
        return sqrt(energy / 4_096)
    }
}

private final class FixtureAnchor: NSObject {}
