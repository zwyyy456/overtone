import AVFoundation
import Foundation

struct TrackWaveform: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case pcmPeak, loudnessDecibels }

    static let binCount = 180
    let kind: Kind
    let values: [Float]

    var barHeights: [Float] {
        switch kind {
        case .pcmPeak: values.map { min(1, max(0, $0)) }
        case .loudnessDecibels: values.map { min(1, max(0, ($0 + 60) / 60)) }
        }
    }

    static func analyze(_ file: TrackFile) async throws -> Self? {
        let reader = try FileDecoder(bytes: LocalBytes(url: file.url, root: file.root), qos: .utility)
        defer { reader.cancel() }
        return try await withTaskCancellationHandler {
            let format = try await reader.open(at: 0)
            let frameCount = (format.duration * format.sampleRate).rounded()
            guard frameCount > 0 else { return nil }
            var peaks = [Float](repeating: 0, count: Int(min(Double(binCount), frameCount)))
            var offset = 0
            while let pcm = try await reader.next() {
                try Task.checkCancellation()
                append(pcm, to: &peaks, offset: offset, totalFrames: frameCount)
                offset += Int(pcm.frameLength)
            }
            guard offset > 0 else { return nil }
            return Self(kind: .pcmPeak, values: peaks)
        } onCancel: {
            reader.cancel()
        }
    }

    private static func append(_ pcm: AVAudioPCMBuffer, to peaks: inout [Float], offset: Int, totalFrames: Double) {
        guard let channels = pcm.floatChannelData else { return }
        let scale = Double(peaks.count) / totalFrames
        for frame in 0..<Int(pcm.frameLength) {
            let index = min(peaks.count - 1, Int(Double(offset + frame) * scale))
            for channel in 0..<Int(pcm.format.channelCount) {
                let value = abs(channels[channel][frame])
                if value.isFinite { peaks[index] = max(peaks[index], value) }
            }
        }
    }
}
