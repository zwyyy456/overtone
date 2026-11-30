import Foundation
import MediaPlayer

@MainActor
final class NowPlaying {
    private var targets: [(MPRemoteCommand, Any)] = []
    private var lease: UUID?

    func activate(play: @escaping @MainActor @Sendable () -> Void,
                  pause: @escaping @MainActor @Sendable () -> Void,
                  toggle: @escaping @MainActor @Sendable () -> Void,
                  next: @escaping @MainActor @Sendable () -> Void,
                  previous: @escaping @MainActor @Sendable () -> Void,
                  seek: @escaping @MainActor @Sendable (Double) -> Void) {
        guard targets.isEmpty else { return }
        let lease = UUID()
        self.lease = lease
        let center = MPRemoteCommandCenter.shared()
        bind(center.playCommand, lease: lease, play)
        bind(center.pauseCommand, lease: lease, pause)
        bind(center.togglePlayPauseCommand, lease: lease, toggle)
        bind(center.nextTrackCommand, lease: lease, next)
        bind(center.previousTrackCommand, lease: lease, previous)
        let command = center.changePlaybackPositionCommand
        command.isEnabled = true
        targets.append((command, command.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let seconds = event.positionTime
            Task { @MainActor in
                guard self?.lease == lease else { return }
                seek(seconds)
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

    func publish(_ entry: QueueEntry, position: Double, duration: Double, playing: Bool) {
        guard !targets.isEmpty else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: entry.display.title,
            MPMediaItemPropertyArtist: entry.display.artists.joined(separator: ", "),
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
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
