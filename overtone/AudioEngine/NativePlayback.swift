import AVFoundation
import Foundation
import OvertoneCore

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
        let transport: String
        let remote: RemoteBytes.Resource?
        var nextMediaTime: Double
        var completedTime: Double
        var firstBuffer: AVAudioPCMBuffer?
        var segments: [ScheduledSegment] = []
        var finished = false
        var failure: (any Error)?

        init(entryID: UUID, decoder: Decoder, format: FileDecoder.Format,
             transport: String, remote: RemoteBytes.Resource?, position: Double, firstBuffer: AVAudioPCMBuffer) {
            self.entryID = entryID
            self.decoder = decoder
            self.format = format
            self.transport = transport
            self.remote = remote
            nextMediaTime = position
            completedTime = position
            self.firstBuffer = firstBuffer
        }
    }

    private var engine: AVAudioEngine
    private var node = AVAudioPlayerNode()
    private var eq = AVAudioUnitEQ(numberOfBands: 3)
    private var configurationObserver: NSObjectProtocol?
    private var current: Track?
    private var successor: Track?
    private var pump: Task<Void, Never>?
    private var context = PlaybackContext(generation: 0, batchID: UUID())
    private var nextPlayerFrame: Int64 = 0
    private var wantsPlayback = false
    private var onEnd: (() -> Void)?
    private var onError: ((UUID, any Error) -> Void)?
    private var onBuffering: ((Bool) -> Void)?
    private var onAdvance: ((UUID) -> Void)?

    init(engine: AVAudioEngine = AVAudioEngine()) {
        self.engine = engine
        configureNodes()
    }

    isolated deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    private func configureNodes() {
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
    var duration: Double { current?.format.duration ?? 0 }
    var fileDuration: Double? {
        guard let current, case .file = current.decoder else { return nil }
        return current.format.duration
    }

    func remoteResource(for entryID: UUID) -> RemoteBytes.Resource? {
        guard let current, current.entryID == entryID else { return nil }
        return current.remote
    }

    func signalChain(eqEnabled: Bool) -> String? {
        guard let current else { return nil }
        let format = current.format
        func rate(_ sampleRate: Double) -> String { sampleRate.formatted(.number.precision(.fractionLength(0))) }
        let bitDepth = format.sourceBitDepth.map { " · \($0)-bit" } ?? ""
        let resampling = format.sourceSampleRate == format.sampleRate ? "" : " (SRC)"
        var stages = [
            [format.codec, "\(rate(format.sourceSampleRate)) Hz"].compactMap { $0 }.joined(separator: " ") + bitDepth,
            current.transport,
            "Float32 PCM \(rate(format.sampleRate)) Hz · \(format.channels) ch" + resampling
        ]
        if format.loudness?.multiplier(for: loudnessMode) ?? 1 != 1 { stages.append("Loudness compensation") }
        if eqEnabled { stages.append("EQ") }
        if engine.isRunning {
            let output = engine.outputNode.outputFormat(forBus: 0)
            if output.sampleRate > 0 && output.channelCount > 0 {
                stages.append("Output \(rate(output.sampleRate)) Hz · \(output.channelCount) ch")
            }
        }
        let timingNote = format.hasGaplessTiming ? "" : "\nGapless timing unavailable"
        return "Native · " + stages.joined(separator: " → ") + timingNote
    }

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
                 reusingRemote: RemoteBytes.Resource? = nil,
                 ended: @escaping () -> Void, failed: @escaping (UUID, any Error) -> Void,
                 buffering: @escaping (Bool) -> Void, advanced: @escaping (UUID) -> Void,
                 outputChanged: (@MainActor @Sendable () -> Void)? = nil) async throws {
        stop()
        context = PlaybackContext(generation: generation, batchID: UUID())
        let context = self.context
        let track = try await open(resource, entryID: entryID, at: position, reusingRemote: reusingRemote)
        guard !Task.isCancelled, context == self.context else {
            track.decoder.cancel()
            throw CancellationError()
        }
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
        if let outputChanged {
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.context == context, !self.engine.isRunning else { return }
                    outputChanged()
                }
            }
        }
        try await fill(context, limit: supportsLookahead ? 4 : 1)
        if let failure = current?.failure { throw failure }
    }

    func preload(_ resource: PlaybackResources.Resource, entryID: UUID) async throws {
        let context = self.context
        guard supportsLookahead, let sampleRate = current?.format.sampleRate else { return }
        if case .sequentialMP3 = resource { return }
        let track = try await open(resource, entryID: entryID, at: 0, processingSampleRate: sampleRate)
        guard !Task.isCancelled, context == self.context, let current, successor == nil,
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

    #if os(iOS)
    func resetAudioObjects() {
        stop()
        engine = AVAudioEngine()
        node = AVAudioPlayerNode()
        eq = AVAudioUnitEQ(numberOfBands: 3)
        configureNodes()
    }
    #endif

    func stop() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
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
                      processingSampleRate: Double? = nil, reusingRemote: RemoteBytes.Resource? = nil) async throws -> Track {
        do {
            return try await openTrack(resource, entryID: entryID, at: position,
                                       processingSampleRate: processingSampleRate, reusingRemote: reusingRemote)
        } catch {
            guard case let .sequentialMP3(stream) = resource, let original = stream.originalFallback else { throw error }
            switch error {
            case PlaybackFailure.unsupportedRepresentation, LibraryError.unsupportedAudio, LibraryError.invalidResponse:
                try Task.checkCancellation()
                return try await openTrack(.remote(original), entryID: entryID, at: position,
                                           processingSampleRate: processingSampleRate, reusingRemote: reusingRemote)
            default: throw error
            }
        }
    }

    private func openTrack(_ resource: PlaybackResources.Resource, entryID: UUID, at position: Double,
                           processingSampleRate: Double?, reusingRemote: RemoteBytes.Resource?) async throws -> Track {
        let decoder: Decoder
        let transport: String
        let remote: RemoteBytes.Resource?
        let detectFormat: () async throws -> FileDecoder.Format
        switch resource {
        case let .local(url, root):
            transport = "Original file"
            remote = nil
            let file = try FileDecoder(bytes: LocalBytes(url: url, root: root))
            decoder = .file(file)
            detectFormat = { try await file.open(at: position, processingSampleRate: processingSampleRate) }
        case let .remote(request, onInitialBytes):
            transport = "HTTP Range original"
            let bytes: RemoteBytes
            if let reusingRemote, reusingRemote.canReuse(for: request) {
                bytes = RemoteBytes(resource: reusingRemote)
            } else {
                bytes = try await RemoteBytes.open(request, onInitialBytes: onInitialBytes)
            }
            remote = bytes.resource
            let file = FileDecoder(bytes: bytes)
            decoder = .file(file)
            detectFormat = { try await file.open(at: position, processingSampleRate: processingSampleRate) }
        case let .sequentialMP3(resource):
            transport = "HTTP MP3 transcode"
            remote = nil
            let stream = try await resource.open(position)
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
            return Track(entryID: entryID, decoder: decoder, format: format, transport: transport, remote: remote,
                         position: start, firstBuffer: first)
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
        guard segment.context == context, engine.isRunning,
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
            catch {
                if context == self.context, let current { onError?(current.entryID, error) }
            }
            guard context == self.context else { return }
            pump = nil
            finishEntries()
        }
    }

    private func finishEntries() {
        while let current, current.finished, current.segments.isEmpty {
            if let failure = current.failure { onError?(current.entryID, failure); return }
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
