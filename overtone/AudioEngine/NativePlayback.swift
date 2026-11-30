import AVFoundation
import Foundation

@MainActor
final class NativePlayback {
    private enum Decoder: Sendable {
        case file(FileDecoder)
        case sequential(MP3StreamDecoder)

        func cancel() {
            switch self {
            case let .file(decoder): decoder.cancel()
            case let .sequential(decoder): decoder.cancel()
            }
        }

        func next() async throws -> AVAudioPCMBuffer? {
            switch self {
            case let .file(decoder): try await decoder.next()
            case let .sequential(decoder): try await decoder.next()
            }
        }
    }

    private final class Track {
        let token = UUID()
        let entryID: UUID
        let decoder: Decoder
        let format: FileDecoder.Format
        var nextMediaTime: Double
        var completedTime: Double
        var firstBuffer: AVAudioPCMBuffer?
        var segments: [ScheduledSegment] = []
        var finished = false
        var failure: (any Error)?

        init(entryID: UUID, decoder: Decoder, format: FileDecoder.Format,
             position: Double, firstBuffer: AVAudioPCMBuffer) {
            self.entryID = entryID
            self.decoder = decoder
            self.format = format
            nextMediaTime = position
            completedTime = position
            self.firstBuffer = firstBuffer
        }
    }

    private let engine: AVAudioEngine
    private let node = AVAudioPlayerNode()
    private let eq = AVAudioUnitEQ(numberOfBands: 3)
    private var current: Track?
    private var successor: Track?
    private var pump: Task<Void, Never>?
    private var context = PlaybackContext(generation: 0, batchID: UUID())
    private var nextPlayerFrame: Int64 = 0
    private var wantsPlayback = false
    private var onEnd: (() -> Void)?
    private var onError: ((any Error) -> Void)?
    private var onBuffering: ((Bool) -> Void)?
    private var onAdvance: ((UUID) -> Void)?

    init(engine: AVAudioEngine = AVAudioEngine()) {
        self.engine = engine
        engine.attach(node)
        engine.attach(eq)
        for (band, frequency) in zip(eq.bands, [Float(100), 1_000, 10_000]) {
            band.frequency = frequency
            band.bandwidth = 1.5
            band.filterType = .parametric
            band.bypass = false
        }
    }

    var loudnessMode: LoudnessMode = .track
    var supportsLookahead: Bool {
        if case .file = current?.decoder { return true }
        return false
    }
    var codec: String? { current?.format.codec }
    var duration: Double { current?.format.duration ?? 0 }
    var sampleRate: Double { current?.format.sampleRate ?? 0 }
    var channels: AVAudioChannelCount { current?.format.channels ?? 0 }

    private var playerFrame: Int64? {
        guard let time = node.lastRenderTime else { return nil }
        return node.playerTime(forNodeTime: time)?.sampleTime
    }

    var position: Double {
        guard let current else { return 0 }
        guard let frame = playerFrame,
              let segment = current.segments.last(where: { $0.playerStartFrame <= frame })
        else { return current.completedTime }
        let playedFrames = min(segment.frameCount, frame - segment.playerStartFrame)
        let position = segment.mediaStartTime + Double(playedFrames) / segment.playerSampleRate
        return min(duration, max(current.completedTime, position))
    }

    private var scheduled: Int { (current?.segments.count ?? 0) + (successor?.segments.count ?? 0) }

    #if os(macOS)
    func setVolume(_ amount: Float) { node.volume = amount }
    #endif

    func setEQ(_ gains: [Float]) {
        for (band, gain) in zip(eq.bands, gains) { band.gain = gain }
    }

    func prepare(_ resource: PlaybackResources.Resource, entryID: UUID, at position: Double, generation: UInt64,
                 ended: @escaping () -> Void, failed: @escaping (any Error) -> Void,
                 buffering: @escaping (Bool) -> Void, advanced: @escaping (UUID) -> Void) async throws {
        stop()
        context = PlaybackContext(generation: generation, batchID: UUID())
        let context = self.context
        let track = try await open(resource, entryID: entryID, at: position)
        guard context == self.context else { track.decoder.cancel(); throw CancellationError() }
        let format = track.format
        guard let pcm = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: format.channels)
        else { throw LibraryError.unsupportedAudio }

        current = track
        onEnd = ended
        onError = failed
        onBuffering = buffering
        onAdvance = advanced
        engine.disconnectNodeOutput(node)
        engine.disconnectNodeOutput(eq)
        engine.connect(node, to: eq, format: pcm)
        engine.connect(eq, to: engine.mainMixerNode, format: pcm)
        try await fill(context, limit: supportsLookahead ? 4 : 1)
        if let failure = current?.failure { throw failure }
    }

    func preload(_ resource: PlaybackResources.Resource, entryID: UUID) async throws {
        let context = self.context
        guard supportsLookahead, let sampleRate = current?.format.sampleRate else { return }
        if case .sequentialMP3 = resource { return }
        let track = try await open(resource, entryID: entryID, at: 0, processingSampleRate: sampleRate)
        guard context == self.context, let current, successor == nil,
              track.format.channels == current.format.channels else {
            track.decoder.cancel()
            return
        }
        successor = track
        refill()
        await pump?.value
    }

    // A successor already on the player timeline requires a new batch to remove it.
    func discardSuccessor() -> Bool {
        guard let successor else { return true }
        guard successor.firstBuffer != nil else { return false }
        successor.decoder.cancel()
        self.successor = nil
        return true
    }

    func play() throws {
        #if os(iOS)
        if !engine.isInManualRenderingMode {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback)
            try audio.setActive(true)
        }
        #endif
        if !engine.isRunning { try engine.start() }
        wantsPlayback = true
        if scheduled > 0 { node.play() }
        if !supportsLookahead { refill() }
    }

    func pause() {
        wantsPlayback = false
        node.pause()
    }

    func stop() {
        context = PlaybackContext(generation: context.generation, batchID: UUID())
        wantsPlayback = false
        pump?.cancel()
        pump = nil
        current?.decoder.cancel()
        successor?.decoder.cancel()
        current = nil
        successor = nil
        node.stop()
        engine.stop()
        nextPlayerFrame = 0
        onEnd = nil
        onError = nil
        onBuffering = nil
        onAdvance = nil
    }

    private func open(_ resource: PlaybackResources.Resource, entryID: UUID, at position: Double,
                      processingSampleRate: Double? = nil) async throws -> Track {
        let decoder: Decoder
        let detectFormat: () async throws -> FileDecoder.Format
        switch resource {
        case let .local(url, root):
            let file = try FileDecoder(bytes: LocalBytes(url: url, root: root))
            decoder = .file(file)
            detectFormat = { try await file.open(at: position, processingSampleRate: processingSampleRate) }
        case let .remote(request, onInitialBytes):
            let file = try await FileDecoder(bytes: RemoteBytes.open(request, onInitialBytes: onInitialBytes))
            decoder = .file(file)
            detectFormat = { try await file.open(at: position, processingSampleRate: processingSampleRate) }
        case let .sequentialMP3(resource):
            let stream = try resource.open(position)
            let mp3 = MP3StreamDecoder(session: stream.transport, end: stream.end)
            decoder = .sequential(mp3)
            detectFormat = { try await mp3.open(stream.request, duration: resource.duration) }
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let format = try await detectFormat()
            try Task.checkCancellation()
            guard let first = try await decoder.next() else { throw LibraryError.unsupportedAudio }
            try Task.checkCancellation()
            let start = if case .file = decoder { FileDecoder.seekPosition(position, duration: format.duration) }
            else { min(position, format.duration) }
            return Track(entryID: entryID, decoder: decoder, format: format, position: start, firstBuffer: first)
        } onCancel: {
            decoder.cancel()
        }
    }

    private func fill(_ context: PlaybackContext, limit: Int = 4) async throws {
        while context == self.context, scheduled < limit, let current {
            guard current.failure == nil, let track = current.finished ? successor : current,
                  !track.finished else { break }
            do {
                let buffer: AVAudioPCMBuffer?
                if let first = track.firstBuffer {
                    track.firstBuffer = nil
                    buffer = first
                } else {
                    buffer = try await track.decoder.next()
                    try Task.checkCancellation()
                    guard context == self.context else { return }
                }
                if let buffer {
                    schedule(buffer, for: track)
                } else {
                    track.finished = true
                    track.decoder.cancel()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard context == self.context else { return }
                track.finished = true
                track.failure = error
                track.decoder.cancel()
            }
        }
    }

    private func schedule(_ buffer: AVAudioPCMBuffer, for track: Track) {
        nextPlayerFrame = max(nextPlayerFrame, playerFrame ?? 0)
        let segment = ScheduledSegment(entryID: track.entryID, context: context, playerStartFrame: nextPlayerFrame,
                                       mediaStartTime: track.nextMediaTime, frameCount: Int64(buffer.frameLength),
                                       playerSampleRate: track.format.sampleRate)
        let wasEmpty = scheduled == 0
        nextPlayerFrame += segment.frameCount
        track.nextMediaTime += Double(segment.frameCount) / segment.playerSampleRate
        track.segments.append(segment)
        track.format.loudness?.apply(to: buffer, mode: loudnessMode)
        let token = track.token
        let completion: AVAudioPlayerNodeCompletionCallbackType = engine.isInManualRenderingMode ? .dataRendered : .dataPlayedBack
        node.scheduleBuffer(buffer, completionCallbackType: completion) { [weak self] _ in
            Task { @MainActor in self?.consumed(segment, token: token) }
        }
        if wasEmpty {
            if wantsPlayback, !node.isPlaying { node.play() }
            onBuffering?(false)
        }
    }

    private func consumed(_ segment: ScheduledSegment, token: UUID) {
        guard segment.context == context,
              let track = current?.token == token ? current : successor,
              track.token == token else { return }
        track.segments.removeAll { $0.playerStartFrame == segment.playerStartFrame }
        let end = segment.mediaStartTime + Double(segment.frameCount) / segment.playerSampleRate
        track.completedTime = max(track.completedTime, end)
        finishEntries()
        guard segment.context == context, current != nil else { return }
        if scheduled == 0, current?.finished == false { onBuffering?(true) }
        refill()
    }

    private func refill() {
        guard pump == nil else { return }
        let context = self.context
        pump = Task { [weak self] in
            guard let self else { return }
            do { try await fill(context) }
            catch is CancellationError {}
            catch { if context == self.context { onError?(error) } }
            guard context == self.context else { return }
            pump = nil
            finishEntries()
        }
    }

    private func finishEntries() {
        while let current, current.finished, current.segments.isEmpty {
            if let failure = current.failure { onError?(failure); return }
            self.current = successor
            successor = nil
            if let next = self.current {
                onAdvance?(next.entryID)
            } else {
                onEnd?()
            }
        }
    }
}
