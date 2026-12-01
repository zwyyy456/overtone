import Foundation

public enum PlaybackCommand: Sendable {
    case play, pause, toggle, next, previous
    case seek(TimeInterval)
}

public struct PlaybackSnapshot: Sendable {
    public let current: QueueEntry?
    public let position: TimeInterval
    public let duration: TimeInterval
    public let phase: PlaybackPhase

    public init(current: QueueEntry?, position: TimeInterval, duration: TimeInterval, phase: PlaybackPhase) {
        self.current = current
        self.position = position
        self.duration = duration
        self.phase = phase
    }
}
