import AVFoundation
import Foundation
import Observation
import Testing
#if os(macOS)
import AppKit
#endif
import OvertoneCore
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
                                 failed: { _, _ in Issue.record("Native decoding failed"); transitions.finish() },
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

    @Test(arguments: [44_100.0, 48_000.0]) func seekUsesSourceFramesWhenDecoderResamples(sourceRate: Double) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let targetRate = sourceRate == 44_100 ? 48_000.0 : 44_100.0
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sourceRate, channels: 1))
        let url = try fixture(in: folder, format: format, frames: AVAudioFrameCount(sourceRate * 0.75), value: 0.5)
        let decoder = try FileDecoder(bytes: LocalBytes(url: url, root: folder))
        defer { decoder.cancel() }

        let decoded = try await decoder.open(at: 0.3, processingSampleRate: targetRate)
        #expect(decoded.sampleRate == targetRate)
        #expect(decoded.sourceSampleRate == sourceRate)
        #expect(decoded.duration == 0.75)
        let pcm = try #require(try await decoder.next())
        #expect(pcm.frameLength == AVAudioFrameCount((targetRate * 0.45).rounded()))
        #expect(try await decoder.next() == nil)

        let shorter = try FileDecoder(bytes: LocalBytes(url: url, root: folder))
        defer { shorter.cancel() }
        _ = try await shorter.open(at: 120, processingSampleRate: targetRate)
        #expect(try await shorter.next()?.frameLength == AVAudioFrameCount((targetRate * 0.01).rounded()))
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
        #expect(coordinator.current?.display.duration == nil)
        if replaceSuccessfully {
            let decoded = try #require(coordinator.decodedFileDuration)
            #expect(decoded > 0)
            coordinator.seek(0.1)
            #expect(coordinator.decodedFileDuration == decoded)
        } else {
            #expect(coordinator.decodedFileDuration == nil)
        }
        coordinator.stop()
        #expect(coordinator.decodedFileDuration == nil)
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func anOldRenderCompletionCannotFinishTheReplacementTrack() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let old = try fixture(in: folder, format: format, frames: 256, value: 0.125)
        let new = try fixture(in: folder, format: format, frames: 256, value: 0.5)
        let engine = AVAudioEngine()
        let native = NativePlayback(engine: engine)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
        defer { native.stop() }

        var oldEnds = 0
        let (finished, completion) = AsyncStream<Void>.makeStream()
        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        try await native.prepare(.local(old, root: folder), entryID: UUID(), at: 0, generation: 1,
                                 ended: { oldEnds += 1 }, failed: { _, _ in Issue.record("Old file did not prepare") },
                                 buffering: { _ in }, advanced: { _ in })
        try native.play()
        try #require(engine.renderOffline(256, to: output) == .success)
        native.stop()

        try await native.prepare(.local(new, root: folder), entryID: UUID(), at: 0, generation: 2,
                                 ended: { completion.finish() },
                                 failed: { _, _ in Issue.record("Replacement file did not prepare"); completion.finish() },
                                 buffering: { _ in }, advanced: { _ in })
        try native.play()
        try #require(engine.renderOffline(256, to: output) == .success)
        let first = try #require(output.floatChannelData?.pointee)
        #expect(first[0] > 0.25)
        for await _ in finished {}
        #expect(oldEnds == 0)
    }

    #if os(macOS)
    @MainActor @Test(.timeLimit(.minutes(1)))
    func workspaceWakeRebuildsNativeAtTheSavedPositionWithoutResuming() async throws {
        let file = try #require(Bundle(for: NativePlaybackFixture.self).url(forResource: "trimmed", withExtension: "opus"))
        let resources = PlaybackResources()
        let entry = QueueEntry(reference: SourceItemRef(sourceID: UUID(), namespace: "file", remoteID: "fixture.opus"),
                               display: TrackSnapshot(title: "Fixture", artists: [], duration: 0.55))
        var opens = 0
        let coordinator = PlaybackCoordinator(resources: resources, resolve: { reference in
            opens += 1
            return await resources.register(.local(file, root: file.deletingLastPathComponent()), reference: reference)
        }, musicSource: { _ in false })
        defer { coordinator.stop() }
        coordinator.observeAudioEnvironment()

        func waitForPause(after count: Int) async {
            while coordinator.phase != .failed && (coordinator.phase != .paused || opens < count) {
                await withCheckedContinuation { continuation in
                    withObservationTracking { _ = coordinator.phase } onChange: { continuation.resume() }
                }
            }
        }

        coordinator.replace(with: [entry], at: 0)
        coordinator.pause()
        await waitForPause(after: 1)
        try #require(coordinator.phase == .paused)
        coordinator.seek(0.2)
        await waitForPause(after: 2)
        try #require(coordinator.phase == .paused)

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await waitForPause(after: 3)
        #expect(opens == 3)
        #expect(coordinator.current?.id == entry.id)
        #expect(abs(coordinator.position - 0.2) < 0.001)
        #expect(coordinator.intent == .pause)
        #expect(coordinator.phase == .paused)
    }
    #endif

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

    @MainActor @Test func musicQueueUsesLiveIDsForRepeatedSongs() {
        let reference = SourceItemRef(sourceID: UUID(), namespace: "library", remoteID: "same-song")
        let display = TrackSnapshot(title: "Fixture", artists: [])
        let entries = (0..<2).map { _ in QueueEntry(reference: reference, display: display) }
        let liveIDs = ["prepared-first", "prepared-second"]

        let current = MusicPlayback.currentIndex(id: "prepared-second", in: liveIDs, expectedCount: entries.count)
        #expect(current.map { entries[$0].id } == entries[1].id)
        #expect(MusicPlayback.currentIndex(id: "submitted-second", in: liveIDs, expectedCount: entries.count) == nil)
        #expect(MusicPlayback.currentIndex(id: "prepared-second", in: liveIDs, expectedCount: entries.count + 1) == nil)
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
