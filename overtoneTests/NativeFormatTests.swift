import AVFoundation
import Foundation
import Testing
@testable import overtone

struct NativeFormatTests {
    struct LosslessFixture: Sendable {
        let name: String
        let fileExtension: String
        let rate: Double
        let channels: Int
        let frames: Int
    }

    @Test(arguments: [
        LosslessFixture(name: "reference-44100-1-16", fileExtension: "flac", rate: 44_100, channels: 1, frames: 1_409),
        LosslessFixture(name: "reference-192000-2-24", fileExtension: "m4a", rate: 192_000, channels: 2, frames: 96_017),
        LosslessFixture(name: "reference-96000-2-24", fileExtension: "wav", rate: 96_000, channels: 2, frames: 913),
        LosslessFixture(name: "reference-44100-1-16", fileExtension: "aiff", rate: 44_100, channels: 1, frames: 257)
    ])
    func decodesLosslessSourceSamplesWithoutPadding(fixture: LosslessFixture) async throws {
        let url = try bundledFile(fixture.name, fixture.fileExtension)
        let decoder = try FileDecoder(bytes: LocalBytes(url: url, root: url.deletingLastPathComponent()))
        defer { decoder.cancel() }
        let format = try await decoder.open(at: 0)
        #expect(format.sampleRate == fixture.rate)
        #expect(format.channels == fixture.channels)
        #expect(format.duration == Double(fixture.frames) / fixture.rate)
        #expect(format.hasGaplessTiming)
        #expect(format.sourceSampleRate == fixture.rate)
        if fixture.channels == 2 { #expect(format.sourceBitDepth == 24) }
        var frame = 0
        var chunks: [Int] = []
        var peakError: Float = 0
        while let buffer = try await decoder.next() {
            let channelData = try #require(buffer.floatChannelData)
            let count = Int(buffer.frameLength)
            for channel in 0..<fixture.channels {
                for offset in 0..<count {
                    let phase = ((frame + offset) / 128 % 127) - 63
                    let level = phase * (channel == 0 ? 42 : -31)
                    let sample = fixture.channels == 2 ? Float(level * 256 + phase) / 8_388_608 : Float(level) / 32_768
                    peakError = max(peakError, abs(channelData[channel][offset] - sample))
                }
            }
            frame += count
            chunks.append(count)
        }
        #expect(frame == fixture.frames)
        #expect(chunks.last == fixture.frames % Int(fixture.rate / 2))
        #expect(peakError == 0)
    }

    @Test(arguments: [("reference-48000-1-16", "m4a", 26_483, true),
                      ("reference-48000-1-16", "aac", 27 * 1_024, false),
                      ("reference-48000-1-16", "mp3", 24 * 1_152, false),
                      ("reference-lame", "mp3", 26_483, true),
                      ("sequential-tone", "mp3", 54 * 1_152, false)])
    func lossyDecoderUsesTimingRecognizedByAudioToolbox(name: String, fileExtension: String,
                                                      expectedFrames: Int, knownTiming: Bool) async throws {
        let url = try bundledFile(name, fileExtension)
        let decoder = try FileDecoder(bytes: LocalBytes(url: url, root: url.deletingLastPathComponent()))
        defer { decoder.cancel() }
        let format = try await decoder.open(at: 0)
        #expect(format.sampleRate == 48_000)
        #expect(format.channels == 1)
        #expect(format.hasGaplessTiming == knownTiming)
        var frames = 0
        while let buffer = try await decoder.next() { frames += Int(buffer.frameLength) }
        #expect(frames == expectedFrames)
    }

    @Test func truncatedContainerFailsPreparation() async throws {
        let url = try bundledFile("reference-48000-1-16", "m4a")
        let incomplete = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString).appendingPathExtension("m4a")
        defer { try? FileManager.default.removeItem(at: incomplete) }
        try Data(contentsOf: url).prefix(16).write(to: incomplete)
        let decoder = try FileDecoder(bytes: LocalBytes(url: incomplete, root: incomplete.deletingLastPathComponent()))
        defer { decoder.cancel() }
        await #expect(throws: (any Error).self) { _ = try await decoder.open(at: 0) }
    }

    private func bundledFile(_ name: String, _ fileExtension: String) throws -> URL {
        try #require(Bundle(for: NativeFormatFixture.self).url(forResource: name, withExtension: fileExtension))
    }
}

private final class NativeFormatFixture: NSObject {}
