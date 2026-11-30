import Accelerate
import AVFoundation
import Foundation

enum LoudnessMode: String, CaseIterable, Identifiable, Sendable {
    case off, track, album
    var id: Self { self }
}

struct TrackLoudness: Codable, Equatable, Sendable {
    enum Reference: String, Codable, Sendable { case opusR128, replayGain }
    enum Source: String, Codable, Sendable { case opusTags, vorbisComments }
    enum PeakUnit: String, Codable, Sendable { case linearSample }

    struct Gain: Codable, Equatable, Sendable {
        let decibels: Double
        var peak: Double? = nil
        var peakUnit: PeakUnit? = nil
    }

    struct ReplayGainTags: Codable, Equatable, Sendable {
        private var trackDB: Double?
        private var albumDB: Double?
        private var trackPeak: Double?
        private var albumPeak: Double?

        mutating func set(_ key: String, _ value: String) {
            switch key {
            case "REPLAYGAIN_TRACK_GAIN": if trackDB == nil { trackDB = Self.decibels(value) }
            case "REPLAYGAIN_ALBUM_GAIN": if albumDB == nil { albumDB = Self.decibels(value) }
            case "REPLAYGAIN_TRACK_PEAK": if trackPeak == nil { trackPeak = Self.peak(value) }
            case "REPLAYGAIN_ALBUM_PEAK": if albumPeak == nil { albumPeak = Self.peak(value) }
            default: break
            }
        }

        var profile: TrackLoudness? {
            guard trackDB != nil || albumDB != nil else { return nil }
            func gain(_ db: Double?, peak: Double?) -> Gain? {
                db.map { Gain(decibels: $0, peak: peak, peakUnit: peak == nil ? nil : .linearSample) }
            }
            return TrackLoudness(reference: .replayGain, source: .vorbisComments,
                track: gain(trackDB, peak: trackPeak), album: gain(albumDB, peak: albumPeak),
                decoderAppliesHeaderGain: false)
        }

        private static func decibels(_ value: String) -> Double? {
            let text = value.lowercased()
            let number = text.hasSuffix("db") ? String(text.dropLast(2)) : text
            guard let amount = Double(number.trimmingCharacters(in: .whitespaces)), amount.isFinite,
                  Float(pow(10, amount / 20)).isFinite else { return nil }
            return amount
        }

        private static func peak(_ value: String) -> Double? {
            guard let amount = Double(value), amount.isFinite, amount > 0 else { return nil }
            return amount
        }
    }

    let reference: Reference
    let source: Source
    let track: Gain?
    let album: Gain?
    let decoderAppliesHeaderGain: Bool
    var analysisVersion = 1

    func multiplier(for mode: LoudnessMode) -> Float {
        let gain: Gain? = switch mode {
        case .off: nil
        case .track: track
        case .album: album
        }
        guard let gain else { return 1 }
        let linear = pow(10, gain.decibels / 20)
        if gain.peakUnit == .linearSample, let peak = gain.peak, peak > 0 {
            return Float(min(linear, 1 / peak))
        }
        return Float(linear)
    }

    func apply(to buffer: AVAudioPCMBuffer, mode: LoudnessMode) {
        var scale = multiplier(for: mode)
        guard scale != 1, let channels = buffer.floatChannelData else { return }
        for channel in 0..<Int(buffer.format.channelCount) {
            vDSP_vsmul(channels[channel], 1, &scale, channels[channel], 1, vDSP_Length(buffer.frameLength))
        }
    }
}
