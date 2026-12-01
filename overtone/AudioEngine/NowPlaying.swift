import Foundation
import OvertoneCore
import MediaPlayer

@MainActor
final class NowPlaying {
    private var targets: [(MPRemoteCommand, Any)] = []
    private var lease: UUID?
    var ownsCommands: Bool { lease != nil }

    func activate(send: @escaping @MainActor @Sendable (PlaybackCommand) -> Void) {
        guard targets.isEmpty else { return }
        let lease = UUID()
        self.lease = lease
        let center = MPRemoteCommandCenter.shared()
        bind(center.playCommand, lease: lease) { send(.play) }
        bind(center.pauseCommand, lease: lease) { send(.pause) }
        bind(center.togglePlayPauseCommand, lease: lease) { send(.toggle) }
        bind(center.nextTrackCommand, lease: lease) { send(.next) }
        bind(center.previousTrackCommand, lease: lease) { send(.previous) }
        let command = center.changePlaybackPositionCommand
        command.isEnabled = true
        targets.append((command, command.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let seconds = event.positionTime
            Task { @MainActor in
                guard self?.lease == lease else { return }
                send(.seek(seconds))
            }
            return .success
        }))
    }

    private func bind(_ command: MPRemoteCommand, lease: UUID, _ action: @escaping @MainActor @Sendable () -> Void) {
        command.isEnabled = true
        targets.append((command, command.addTarget { [weak self] _ in
            Task { @MainActor in
                guard self?.lease == lease else { return }
                action()
            }
            return .success
        }))
    }

    func publish(_ snapshot: PlaybackSnapshot) {
        guard !targets.isEmpty, let entry = snapshot.current else { return }
        let playing = snapshot.phase == .playing
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: entry.display.title,
            MPMediaItemPropertyArtist: entry.display.artists.joined(separator: ", "),
            MPMediaItemPropertyPlaybackDuration: snapshot.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.position,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0
        ]
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        #endif
    }

    func release() {
        guard !targets.isEmpty else { return }
        lease = nil
        for (command, token) in targets { command.removeTarget(token) }
        targets = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
    }
}
