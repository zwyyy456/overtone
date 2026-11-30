import AVFoundation
import Foundation
import Observation
import Testing
@testable import overtone

struct NativePlaybackTests {
    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [44_100.0, 48_000.0])
    func compatibleTracksRenderWithoutPaddedTailOrGap(nextRate: Double) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let first = try fixture(in: folder, format: format, frames: 3_001, value: 0.125)
        let nextFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: nextRate, channels: 1))
        let secondFrames: AVAudioFrameCount = nextRate == 44_100 ? 7_013 : 7_200
        let second = try fixture(in: folder, format: nextFormat, frames: secondFrames, value: 0.5)
        let reference = try FileDecoder(bytes: LocalBytes(url: second, root: folder))
        defer { reference.cancel() }
        _ = try await reference.open(at: 0, processingSampleRate: format.sampleRate)
        let nextPCM = try #require(try await reference.next())
        let nextSamples = Array(UnsafeBufferPointer(start: try #require(nextPCM.floatChannelData?.pointee),
                                                    count: Int(nextPCM.frameLength)))
        let frames = 3_001 + nextSamples.count
        #expect(nextSamples.count == (nextRate == 44_100 ? 7_013 : 6_615))

        let engine = AVAudioEngine()
        let player = NativePlayback(engine: engine)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        defer { player.stop() }

        let secondID = UUID()
        let (entries, transitions) = AsyncStream<UUID>.makeStream()
        try await player.prepare(.local(first, root: folder), entryID: UUID(), at: 0, generation: 1,
                                 ended: { transitions.finish() },
                                 failed: { _ in Issue.record("Native decoding failed"); transitions.finish() },
                                 buffering: { _ in }, advanced: { _ = transitions.yield($0) })
        let unavailable = folder.appending(path: "missing.caf")
        await #expect(throws: CocoaError.self) {
            try await player.preload(.local(unavailable, root: folder), entryID: UUID())
        }
        try await player.preload(.local(second, root: folder), entryID: secondID)
        try player.play()

        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        var position = 0
        var maxError: Float = 0
        var mixerGain: Float = 1
        while position < frames {
            let frameCount = AVAudioFrameCount(min(512, frames - position))
            let status = try engine.renderOffline(frameCount, to: output)
            try #require(status == .success)
            let samples = try #require(output.floatChannelData?.pointee)
            try #require(output.frameLength == frameCount)
            // The output mixer may apply its pan law even when input and output are mono.
            if position == 0 {
                mixerGain = samples[0] / 0.125
                try #require(mixerGain > 0.5)
            }
            for index in 0..<Int(output.frameLength) {
                let successorIndex = position + index - 3_001
                let source = successorIndex < 0 ? 0.125 : nextSamples[successorIndex]
                maxError = max(maxError, abs(samples[index] - source * mixerGain))
            }
            position += Int(output.frameLength)
        }
        #expect(maxError < 0.000_01)
        var advanced: [UUID] = []
        for await id in entries { advanced.append(id) }
        #expect(advanced == [secondID])
    }

    @Test func seekUsesSourceFramesWhenDecoderResamples() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let url = try fixture(in: folder, format: format, frames: 36_000, value: 0.5)
        let decoder = try FileDecoder(bytes: LocalBytes(url: url, root: folder))
        defer { decoder.cancel() }

        let decoded = try await decoder.open(at: 0.3, processingSampleRate: 44_100)
        #expect(decoded.sampleRate == 44_100)
        #expect(decoded.duration == 0.75)
        let pcm = try #require(try await decoder.next())
        #expect(pcm.frameLength == 19_845)
        #expect(try await decoder.next() == nil)

        let shorter = try FileDecoder(bytes: LocalBytes(url: url, root: folder))
        defer { shorter.cancel() }
        _ = try await shorter.open(at: 120, processingSampleRate: 44_100)
        #expect(try await shorter.next()?.frameLength == 441)
    }

    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func changedRemoteVersionReopensOnlyOnce(replaceSuccessfully: Bool) async throws {
        let file = try #require(Bundle(for: NativePlaybackFixture.self).url(forResource: "trimmed", withExtension: "opus"))
        let resources = PlaybackResources()
        let reference = SourceItemRef(sourceID: UUID(), namespace: "path", remoteID: "fixture.opus")
        let entry = QueueEntry(reference: reference, display: TrackSnapshot(title: "Fixture", artists: []))
        var resolutions: [SourceItemRef] = []
        let coordinator = PlaybackCoordinator(resources: resources, resolve: { reference in
            resolutions.append(reference)
            if resolutions.count == 1 || !replaceSuccessfully { throw PlaybackFailure.contentChanged }
            return await resources.register(.local(file, root: file.deletingLastPathComponent()), reference: reference)
        }, musicSource: { _ in false })
        defer { coordinator.stop() }

        coordinator.replace(with: [entry], at: 0)
        coordinator.pause()
        while coordinator.phase != .paused && coordinator.phase != .failed {
            await withCheckedContinuation { continuation in
                withObservationTracking { _ = coordinator.phase } onChange: { continuation.resume() }
            }
        }

        #expect(resolutions == [reference, reference])
        #expect(coordinator.current?.id == entry.id)
        #expect(coordinator.phase == (replaceSuccessfully ? .paused : .failed))
    }

    @MainActor @Test func musicWindowFollowsEntryOccurrencesAndNeverCrossesNativePlayback() {
        let music = UUID()
        let native = UUID()
        let display = TrackSnapshot(title: "Fixture", artists: [])
        let reference = SourceItemRef(sourceID: music, namespace: "library", remoteID: "same-song")
        let repeats = (0..<10).map { _ in QueueEntry(reference: reference, display: display) }
        let nativeEntry = QueueEntry(reference: SourceItemRef(sourceID: native, namespace: "file", remoteID: "elsewhere"),
                                     display: display)
        let queue = repeats + [nativeEntry, QueueEntry(reference: reference, display: display)]
        let initial = PlaybackCoordinator.musicFollowers(in: queue, after: repeats[0].id, limit: 7) { $0 == music }
        #expect(initial.map(\.id) == repeats[1...7].map(\.id))
        let refill = PlaybackCoordinator.musicFollowers(in: queue, after: repeats[7].id, limit: 4) { $0 == music }
        #expect(refill.map(\.id) == repeats[8...].map(\.id))
    }

    private func fixture(in folder: URL, format: AVAudioFormat, frames: AVAudioFrameCount, value: Float) throws -> URL {
        let url = folder.appending(path: UUID().uuidString).appendingPathExtension("caf")
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channel = try #require(buffer.floatChannelData?.pointee)
        channel.initialize(repeating: value, count: Int(frames))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        file.close()
        return url
    }
}

private final class NativePlaybackFixture: NSObject {}
