import AVFoundation
import Foundation
import OvertoneCore
import MusicKit
import Observation
import OSLog
#if os(macOS)
import AppKit
#endif

@MainActor @Observable
final class PlaybackCoordinator {
    typealias Repeat = PlaybackQueueState.RepeatMode

    private let native = NativePlayback()
    private let music = MusicPlayback()
    private let nowPlaying = NowPlaying()
    private let resources: PlaybackResources
    private let resolve: (SourceItemRef) async throws -> PlaybackPlan
    private let musicSource: (UUID) -> Bool
    private let log = Logger(subsystem: "tech.hyperseek.overtone", category: "playback")
    private let queuePersistence = AsyncStream<PlaybackQueueState>.makeStream(bufferingPolicy: .bufferingNewest(1))
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var lookahead: Task<Void, Never>?
    @ObservationIgnored private var musicRefill: Task<Void, Never>?
    private var musicRefillTail: UUID?
    private var pendingMusicIntent: PlaybackIntent?
    private var nativeTarget: UUID?
    private var generation: UInt64 = 0
    private var engine: EngineKind?
    private var ready = false
    #if os(iOS)
    private var interrupted = false
    #endif
    private var wasMusicPlaying = false
    private var lastMusicStatus: MusicKit.MusicPlayer.PlaybackStatus?
    private var orderedQueue: [QueueEntry] = []
    private(set) var queue: [QueueEntry] = []
    private(set) var current: QueueEntry?
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var decodedFileDuration: Double?
    private(set) var intent: PlaybackIntent = .pause
    private(set) var phase: PlaybackPhase = .idle
    private(set) var error: String?
    private(set) var format: String?
    private(set) var shuffle = false
    var repeatMode: Repeat = .off {
        didSet {
            guard repeatMode != oldValue else { return }
            if engine == .appleMusic, let current, (oldValue == .one) != (repeatMode == .one) {
                begin(current, at: position)
            } else if engine == .native {
                refreshNativeSuccessor()
            }
            checkpointQueue()
        }
    }
    private(set) var loudnessMode = LoudnessMode(rawValue: UserDefaults.standard.string(forKey: "nativeLoudnessMode") ?? "") ?? .track

    func setLoudnessMode(_ mode: LoudnessMode) {
        guard mode != loudnessMode else { return }
        loudnessMode = mode
        native.loudnessMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "nativeLoudnessMode")
        if engine == .native, ready, let current, native.position < native.duration {
            begin(current, at: native.position)
        }
    }

    var eq: [Float] = [0, 0, 0] {
        didSet {
            native.setEQ(eq)
            if engine == .native && ready { updateNativeFormat() }
        }
    }

    #if os(macOS)
    var nativeVolume = 1.0 { didSet { native.setVolume(Float(nativeVolume)) } }
    #endif

    init(resources: PlaybackResources, resolve: @escaping (SourceItemRef) async throws -> PlaybackPlan,
         musicSource: @escaping (UUID) -> Bool) {
        self.resources = resources
        self.resolve = resolve
        self.musicSource = musicSource
        native.loudnessMode = loudnessMode
    }

    private var audioObservers: [NSObjectProtocol] = []

    private var audioNotificationCenter: NotificationCenter {
        #if os(macOS)
        NSWorkspace.shared.notificationCenter
        #else
        .default
        #endif
    }

    isolated deinit {
        queuePersistence.continuation.finish()
        for observer in audioObservers { audioNotificationCenter.removeObserver(observer) }
    }

    func observeAudioEnvironment() {
        guard audioObservers.isEmpty else { return }
        let center = audioNotificationCenter
        #if os(macOS)
        audioObservers = [center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor in self?.recoverNativeOutput() }
        }]
        #else
        audioObservers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] notification in
                guard let value = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: value) else { return }
                let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                Task { @MainActor in self?.interruption(type, options: options) }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] notification in
                guard let value = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: value) else { return }
                Task { @MainActor in self?.routeChanged(reason) }
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
                Task { @MainActor in self?.mediaServicesReset() }
            }
        ]
        #endif
    }

    #if os(iOS)
    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason) {
        guard engine == .native else { return }
        switch reason {
        case .oldDeviceUnavailable:
            pause()
            recoverNativeOutput()
        case .newDeviceAvailable, .routeConfigurationChange, .override:
            recoverNativeOutput()
        default: break
        }
    }

    private func mediaServicesReset() {
        interrupted = false
        if engine == .native, current != nil {
            position = nativeRecoveryPosition
            generation += 1
            transition?.cancel()
            monitor?.cancel()
            monitor = nil
            lookahead?.cancel()
            lookahead = nil
            nativeTarget = nil
            nowPlaying.release()
            ready = false
            intent = .pause
            format = nil
            error = nil
            setPhase(.paused)
        }
        native.resetAudioObjects()
        native.setEQ(eq)
    }

    private func interruption(_ type: AVAudioSession.InterruptionType, options: UInt) {
        switch type {
        case .began:
            guard engine == .native else { return }
            interrupted = true
            native.pause()
            setPhase(.interrupted)
            publish()
        case .ended:
            guard interrupted else { return }
            interrupted = false
            guard engine == .native else { return }
            if !AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) { pause() }
            recoverNativeOutput()
        @unknown default: break
        }
    }
    #endif

    private var nativeRecoveryPosition: Double {
        min(duration, max(position, native.position))
    }

    private func recoverNativeOutput() {
        #if os(iOS)
        guard !interrupted else { return }
        #endif
        guard engine == .native, ready, let current else { return }
        begin(current, at: nativeRecoveryPosition)
    }

    var queueChanges: AsyncStream<PlaybackQueueState> { queuePersistence.stream }

    func restoreQueue(_ state: PlaybackQueueState) {
        guard queue.isEmpty else { return }
        orderedQueue = state.entries
        if let shuffledOrder = state.shuffledOrder {
            let entriesByID = Dictionary(state.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            queue = shuffledOrder.compactMap { entriesByID[$0] }
            shuffle = true
        } else {
            queue = state.entries
        }
        if let id = state.currentID, let entry = queue.first(where: { $0.id == id }) {
            current = entry
            position = state.position
            duration = state.duration
            setPhase(.paused)
        }
        repeatMode = state.repeatMode
    }

    func checkpointQueue() {
        queuePersistence.continuation.yield(PlaybackQueueState(
            entries: orderedQueue, shuffledOrder: shuffle ? queue.map(\.id) : nil,
            currentID: current?.id, position: position, duration: duration, repeatMode: repeatMode
        ))
    }

    func replace(with entries: [QueueEntry], at index: Int) {
        guard entries.indices.contains(index) else { return }
        orderedQueue = entries
        shuffle = false
        queue = entries
        select(entries[index])
    }

    func enqueue(_ entry: QueueEntry) {
        queue.append(entry)
        orderedQueue.append(entry)
        refreshNativeSuccessor()
        refreshMusicWindow()
        checkpointQueue()
    }

    func toggleShuffle() {
        shuffle.toggle()
        if shuffle, let current {
            queue = [current] + queue.filter { $0.id != current.id }.shuffled()
        } else {
            queue = shuffle ? orderedQueue.shuffled() : orderedQueue
        }
        if engine == .appleMusic, let current { begin(current, at: position) }
        else { refreshNativeSuccessor() }
        checkpointQueue()
    }

    func select(_ entry: QueueEntry) {
        intent = .play
        begin(entry, at: 0)
    }

    func resume() {
        intent = .play
        #if os(iOS)
        if interrupted { return }
        #endif
        guard let current else {
            if let first = queue.first { select(first) }
            return
        }
        if phase == .failed || (!ready && phase == .paused) {
            begin(current, at: position)
            return
        }
        guard ready, transition == nil else { return }
        if engine == .native {
            do {
                try native.play()
                updateNativeFormat()
                setPhase(.playing)
                publish()
            } catch { fail(error) }
        } else {
            pendingMusicIntent = .play
            let expected = generation
            transition = Task {
                defer { if generation == expected { transition = nil } }
                defer { if Task.isCancelled { music.stop() } }
                do {
                    try await music.play()
                    guard generation == expected else { return }
                    setPhase(intent == .play ? .playing : .paused)
                    if intent == .pause { music.pause() }
                } catch {
                    if generation == expected && intent == .play { fail(error) }
                }
            }
        }
    }

    func pause() {
        intent = .pause
        native.pause()
        if engine == .appleMusic {
            pendingMusicIntent = .pause
            music.pause()
        }
        if ready { setPhase(.paused); publish() }
        checkpointQueue()
    }

    func toggle() { intent == .play ? pause() : resume() }

    func seek(_ time: Double) {
        guard let current, time.isFinite else { return }
        let target = FileDecoder.seekPosition(time, duration: duration)
        if engine == nil, phase == .paused {
            position = target
            checkpointQueue()
            return
        }
        setPhase(.seeking)
        begin(current, at: target,
              reusingRemote: native.remoteResource(for: current.id))
    }

    func next() { advance(automatic: false) }

    func previous() {
        guard let current, let index = queue.firstIndex(where: { $0.id == current.id }) else { return }
        if position > 3 || index == 0 { seek(0) } else { begin(queue[index - 1], at: 0) }
    }

    func stop() {
        generation += 1
        transition?.cancel()
        monitor?.cancel()
        monitor = nil
        stopNative()
        stopMusic()
        nowPlaying.release()
        engine = nil
        ready = false
        intent = .pause
        current = nil
        position = 0
        duration = 0
        decodedFileDuration = nil
        format = nil
        error = nil
        setPhase(.idle)
        checkpointQueue()
    }

    private func begin(_ entry: QueueEntry, at seconds: Double, canReopen: Bool = true,
                       reusingRemote: RemoteBytes.Resource? = nil) {
        generation += 1
        let expected = generation
        let previous = transition
        previous?.cancel()
        monitor?.cancel()
        monitor = nil
        stopNative()
        stopMusic()
        nowPlaying.release()
        ready = false
        wasMusicPlaying = false
        lastMusicStatus = nil
        if current?.id != entry.id || !canReopen { decodedFileDuration = nil }
        current = entry
        position = seconds
        duration = entry.display.duration ?? 0
        error = nil
        format = nil
        let nextPhase: PlaybackPhase = engine == nil ? .resolving : .switching
        if phase == nextPhase { logPlaybackState() }
        else { setPhase(nextPhase) }
        checkpointQueue()

        transition = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer { if generation == expected { transition = nil } }
            do {
                try Task.checkCancellation()
                if engine == .appleMusic { music.stop() }
                let plan = try await resolve(entry.reference)
                switch plan {
                case let .native(descriptor):
                    guard let resource = await resources.take(descriptor.resourceHandle) else {
                        throw PlaybackFailure.unavailable(reference: entry.reference)
                    }
                    try Task.checkCancellation()
                    engine = .native
                    setPhase(.preparing)
                    var canReopenCurrent = canReopen
                    try await native.prepare(resource, entryID: entry.id, at: seconds, generation: expected,
                                             reusingRemote: reusingRemote,
                                             ended: { [weak self] in
                        guard self?.generation == expected else { return }
                        self?.advance(automatic: true)
                    }, failed: { [weak self] entryID, error in
                        guard let self, generation == expected, current?.id == entryID else { return }
                        handleNativeReadFailure(error, canReopen: canReopenCurrent)
                    }, buffering: { [weak self] buffering in
                        guard let self, generation == expected, ready, intent == .play else { return }
                        setPhase(buffering ? .buffering : .playing)
                        publish()
                    }, advanced: { [weak self] id in
                        guard self?.generation == expected else { return }
                        canReopenCurrent = true
                        self?.didAdvanceNative(to: id)
                    }, outputChanged: { [weak self] in
                        self?.recoverNativeOutput()
                    })
                    try Task.checkCancellation()
                    duration = native.duration
                    decodedFileDuration = native.fileDuration
                    position = native.position
                    activateNowPlaying()
                    #if os(iOS)
                    if intent == .play, !interrupted { try native.play() }
                    #else
                    if intent == .play { try native.play() }
                    #endif
                    updateNativeFormat()
                case let .appleMusic(descriptor):
                    engine = .appleMusic
                    decodedFileDuration = nil
                    let first = (try await AppleMusicSource.song(descriptor), entry)
                    let songs = [first] + (try await resolveMusicFollowers(musicFollowers(after: entry.id, limit: 7)))

                    try Task.checkCancellation()
                    defer { if Task.isCancelled { music.stop() } }
                    setPhase(.preparing)
                    try await music.prepare(songs, position: seconds)
                    try Task.checkCancellation()
                    if intent == .play { try await music.play() }
                    try Task.checkCancellation()
                    if intent == .pause { music.pause() }
                    pendingMusicIntent = intent
                    lastMusicStatus = music.status
                    wasMusicPlaying = music.status == .playing
                    format = "Apple Music · MusicKit"
                }
                ready = true
                #if os(iOS)
                if engine == .native, interrupted {
                    setPhase(.interrupted)
                } else {
                    setPhase(intent == .play ? .playing : .paused)
                }
                #else
                setPhase(intent == .play ? .playing : .paused)
                #endif
                publish()
                startMonitor(expected)
                refreshNativeSuccessor()
            } catch is CancellationError {
                if generation == expected && engine == .appleMusic { music.stop() }
            } catch {
                if generation == expected { handleNativeReadFailure(error, canReopen: canReopen) }
            }
        }
    }

    private func handleNativeReadFailure(_ error: any Error, canReopen: Bool) {
        if canReopen, case PlaybackFailure.contentChanged = error, let current {
            begin(current, at: ready ? native.position : position, canReopen: false)
        } else {
            fail(error)
        }
    }

    private func activateNowPlaying() {
        nowPlaying.activate { [weak self] command in
            switch command {
            case .play: self?.resume()
            case .pause: self?.pause()
            case .toggle: self?.toggle()
            case .next: self?.next()
            case .previous: self?.previous()
            case let .seek(seconds): self?.seek(seconds)
            }
        }
    }

    private func startMonitor(_ expected: UInt64) {
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.generation == expected else { return }
                self?.refreshTime()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    static func musicFollowers(in queue: [QueueEntry], after id: UUID, limit: Int,
                               isMusic: (UUID) -> Bool) -> [QueueEntry] {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return [] }
        return Array(queue.dropFirst(index + 1).prefix(limit).prefix { isMusic($0.reference.sourceID) })
    }

    private func musicFollowers(after id: UUID, limit: Int) -> [QueueEntry] {
        guard repeatMode != .one else { return [] }
        return Self.musicFollowers(in: queue, after: id, limit: limit, isMusic: musicSource)
    }

    private func resolveMusicFollowers(_ followers: [QueueEntry]) async throws -> [(Song, QueueEntry)] {
        var songs: [(Song, QueueEntry)] = []
        for entry in followers {
            try Task.checkCancellation()
            do {
                switch try await resolve(entry.reference) {
                case let .appleMusic(item):
                    songs.append((try await AppleMusicSource.song(item), entry))
                case let .native(asset):
                    _ = await resources.take(asset.resourceHandle)
                    return songs
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                break
            }
        }
        return songs
    }

    private func refreshMusicWindow() {
        guard engine == .appleMusic, ready, musicRefill == nil, let window = music.window, window.remaining <= 3,
              musicRefillTail != window.tail.id, music.status != .stopped else { return }
        let followers = musicFollowers(after: window.tail.id, limit: 7 - window.remaining)
        guard !followers.isEmpty else { return }
        let expected = generation
        musicRefillTail = window.tail.id
        musicRefill = Task { [weak self] in
            guard let self else { return }
            defer { if generation == expected { musicRefill = nil } }
            guard let songs = try? await resolveMusicFollowers(followers), !songs.isEmpty,
                  !Task.isCancelled, generation == expected, engine == .appleMusic, music.status != .stopped else { return }
            music.append(songs, after: window.tail.id)
        }
    }

    private func refreshTime() {
        switch engine {
        case .native:
            if intent == .play && phase == .playing { position = native.position }
        case .appleMusic:
            if music.hasUnmappedEntry { fail(LibraryError.unsupportedAudio); return }
            let previousEntry = current?.id
            let previousPhase = phase
            if let entry = music.current, current?.id != entry.id {
                current = entry
                duration = entry.display.duration ?? 0
            }
            let status = music.status
            let previousStatus = lastMusicStatus
            let changed = previousStatus != status
            lastMusicStatus = status
            if status == .playing {
                wasMusicPlaying = true
                if intent == .pause, pendingMusicIntent == .pause || previousStatus == .interrupted {
                    pendingMusicIntent = .pause
                    if changed { music.pause() }
                } else {
                    if pendingMusicIntent == .play { pendingMusicIntent = nil }
                    if changed, transition == nil, pendingMusicIntent == nil { intent = .play }
                    if intent == .play { setPhase(.playing) }
                }
            } else if status == .paused {
                if pendingMusicIntent == .pause { pendingMusicIntent = nil }
                if changed, transition == nil, pendingMusicIntent == nil { intent = .pause }
                if intent == .pause { setPhase(.paused) }
            } else if status == .interrupted {
                setPhase(.interrupted)
            } else if status == .stopped, wasMusicPlaying, intent == .play,
                      music.current == nil || (music.window?.remaining == 0 && (duration <= 0 || position >= duration - 1)) {
                wasMusicPlaying = false
                advance(automatic: true)
                return
            }
            if music.position.isFinite { position = max(0, music.position) }
            if current?.id != previousEntry || (phase == .paused && phase != previousPhase) { checkpointQueue() }
            refreshMusicWindow()
        case nil: break
        }
    }

    private func followingEntry(after entry: QueueEntry, automatic: Bool) -> QueueEntry? {
        guard let index = queue.firstIndex(where: { $0.id == entry.id }) else { return nil }
        if automatic, repeatMode == .one { return entry }
        if queue.indices.contains(index + 1) { return queue[index + 1] }
        return repeatMode == .all ? queue.first : nil
    }

    private func advance(automatic: Bool) {
        guard let current else { return }
        if let next = followingEntry(after: current, automatic: automatic) {
            begin(next, at: 0)
        } else if automatic {
            stop()
        }
    }

    private func refreshNativeSuccessor() {
        guard engine == .native, ready, native.supportsLookahead, let current else { return }
        let next = followingEntry(after: current, automatic: true).flatMap {
            musicSource($0.reference.sourceID) ? nil : $0
        }
        guard nativeTarget != next?.id else { return }
        lookahead?.cancel()
        guard native.discardSuccessor() else {
            let position = native.position
            if position < native.duration { begin(current, at: position) }
            else { advance(automatic: true) }
            return
        }
        nativeTarget = next?.id
        guard let next else { return }
        let expected = generation
        lookahead = Task { [weak self] in
            guard let self else { return }
            do {
                guard case let .native(descriptor) = try await resolve(next.reference),
                      let resource = await resources.take(descriptor.resourceHandle) else { return }
                try Task.checkCancellation()
                guard generation == expected else { return }
                try await native.preload(resource, entryID: next.id)
            } catch is CancellationError {
            } catch {
                // The ordinary transition will retry the next item when it becomes current.
                log.debug("Native successor preparation failed for generation \(expected)")
            }
        }
    }

    private func didAdvanceNative(to id: UUID) {
        guard let entry = queue.first(where: { $0.id == id }) else { return }
        current = entry
        duration = native.duration
        decodedFileDuration = native.fileDuration
        position = native.position
        updateNativeFormat()
        nativeTarget = nil
        publish()
        refreshNativeSuccessor()
        checkpointQueue()
    }

    private func updateNativeFormat() {
        format = native.signalChain(eqEnabled: eq.contains { $0 != 0 })
    }

    private func stopNative() {
        lookahead?.cancel()
        lookahead = nil
        nativeTarget = nil
        native.stop()
    }

    private func stopMusic() {
        musicRefill?.cancel()
        musicRefill = nil
        musicRefillTail = nil
        pendingMusicIntent = nil
        if engine == .appleMusic { music.stop() }
    }

    private func fail(_ failure: any Error) {
        monitor?.cancel()
        stopNative()
        stopMusic()
        nowPlaying.release()
        ready = false
        decodedFileDuration = nil
        intent = .pause
        if let failure = failure as? PlaybackFailure {
            switch failure {
            case .needsAuthorization: error = "Reconnect the source to play this track."
            case .contentChanged: error = "The source file changed. Retry playback."
            case .unavailable: error = "This track is unavailable on this device."
            default: error = "The source could not play this audio representation."
            }
        } else {
            error = safeDescription(failure)
        }
        setPhase(.failed)
    }

    private func publish() {
        if engine == .native {
            nowPlaying.publish(PlaybackSnapshot(current: current, position: position, duration: duration, phase: phase))
        }
    }

    private func setPhase(_ next: PlaybackPhase) {
        guard phase != next else { return }
        phase = next
        logPlaybackState()
    }

    private func logPlaybackState() {
        let entryID = current?.id.uuidString ?? "-"
        let authority: String
        if nowPlaying.ownsCommands { authority = "native" }
        else if engine == .appleMusic && (ready || phase == .preparing) { authority = "musickit" }
        else { authority = "none" }
        log.debug("""
            uptimeNS=\(DispatchTime.now().uptimeNanoseconds) generation=\(self.generation) entry=\(entryID, privacy: .public) \
            engine=\(self.engine?.rawValue ?? "-", privacy: .public) phase=\(String(describing: self.phase), privacy: .public) \
            intent=\(String(describing: self.intent), privacy: .public) authority=\(authority, privacy: .public)
            """)
    }
}

func safeDescription(_ error: any Error) -> String {
    if let error = error as? LibraryError { return error.localizedDescription }
    if let error = error as? RangeResponse.Failure { return error.localizedDescription }
    if let error = error as? WebDAVScanRequests.Backoff { return error.localizedDescription }
    if case PlaybackFailure.needsAuthorization = error { return "Check the source credentials and connect again." }
    let error = error as NSError
    // Foundation and database descriptions can contain URLs and user data.
    return "The operation failed (\(error.domain) \(error.code))."
}
