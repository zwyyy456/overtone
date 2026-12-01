import AVFoundation
import Foundation
import OvertoneCore
import OvertoneOpus

// libopusfile and the converter are used synchronously by FileDecoder's serial worker.
final class OpusFileDecoder: @unchecked Sendable {
    static let sampleRate = 48_000.0

    private final class Input {
        let bytes: any BlockingByteSource
        var position: Int64 = 0
        var failure: (any Error)?

        init(_ bytes: any BlockingByteSource) { self.bytes = bytes }
    }

    private let input: Input
    private let stream: OpaquePointer
    private let nativeFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let converter: AVAudioConverter?
    private let downmix: Bool
    private var remainingOutputFrames: Int64
    private var conversionFailure: (any Error)?
    let format: FileDecoder.Format

    init(bytes: any BlockingByteSource, seconds: TimeInterval, outputRate: Double?) throws {
        let input = Input(bytes)
        self.input = input
        var callbacks = OpusFileCallbacks(
            read: { raw, buffer, count in
                let source = Unmanaged<Input>.fromOpaque(raw!).takeUnretainedValue()
                let length = min(Int64(count), source.bytes.completeLength - source.position)
                if length <= 0 { return 0 }
                do {
                    let data = try source.bytes.read(at: source.position, count: Int(length))
                    data.copyBytes(to: buffer!, count: data.count)
                    source.position += Int64(data.count)
                    return Int32(data.count)
                } catch {
                    source.failure = error
                    return -1
                }
            },
            seek: { raw, offset, origin in
                let source = Unmanaged<Input>.fromOpaque(raw!).takeUnretainedValue()
                let start: Int64
                switch origin {
                case SEEK_SET: start = 0
                case SEEK_CUR: start = source.position
                case SEEK_END: start = source.bytes.completeLength
                default: return -1
                }
                let (target, overflow) = start.addingReportingOverflow(offset)
                guard !overflow, target >= 0, target <= source.bytes.completeLength else { return -1 }
                source.position = target
                return 0
            },
            tell: { raw in Unmanaged<Input>.fromOpaque(raw!).takeUnretainedValue().position },
            close: nil
        )
        var status: Int32 = 0
        guard let stream = op_open_callbacks(Unmanaged.passUnretained(input).toOpaque(), &callbacks, nil, 0, &status) else {
            throw input.failure ?? OpusStatus(code: status)
        }
        var opened = false
        defer { if !opened { op_free(stream) } }

        let length = op_pcm_total(stream, -1)
        guard length >= 0 else { throw OpusStatus(code: Int32(length)) }
        let duration = Double(length) / Self.sampleRate
        let position = Int64(FileDecoder.seekPosition(seconds, duration: duration) * Self.sampleRate)
        let linkCount = op_link_count(stream)
        let layouts = Set((0..<linkCount).map { op_channel_count(stream, $0) })
        let downmix = layouts.count > 1 || (layouts.first ?? 0) > 2
        let channels = downmix ? 2 : layouts.first ?? 0
        let outputRate = outputRate ?? Self.sampleRate
        guard channels > 0,
              let nativeFormat = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: UInt32(channels)),
              let outputFormat = AVAudioFormat(standardFormatWithSampleRate: outputRate, channels: UInt32(channels)),
              let outputFrames = Int64(exactly: (Double(length - position) * outputRate / Self.sampleRate).rounded())
        else { throw LibraryError.unsupportedAudio }
        var converter: AVAudioConverter?
        if outputRate != Self.sampleRate {
            guard let resampler = AVAudioConverter(from: nativeFormat, to: outputFormat) else {
                throw LibraryError.unsupportedAudio
            }
            resampler.primeMethod = .none
            converter = resampler
        }

        let seek = position > 0 && position < length ? op_pcm_seek(stream, position) : 0
        guard seek == 0 else { throw input.failure ?? OpusStatus(code: seek) }
        let gain = op_set_gain_offset(stream, OP_HEADER_GAIN, 0)
        guard gain == 0 else { throw OpusStatus(code: gain) }

        let tags = op_tags(stream, 0)
        let metadata: ProbedTags? = tags.map {
            ProbedTags(title: Self.tag("TITLE", in: $0), artist: Self.tag("ARTIST", in: $0), album: Self.tag("ALBUM", in: $0))
        }
        self.stream = stream
        self.nativeFormat = nativeFormat
        self.outputFormat = outputFormat
        self.converter = converter
        self.downmix = downmix
        self.remainingOutputFrames = outputFrames
        self.format = FileDecoder.Format(sampleRate: outputRate, channels: UInt32(channels), duration: duration,
            sourceSampleRate: Self.sampleRate, codec: "Opus", hasGaplessTiming: true, metadata: metadata, loudness: Self.loudness(stream, links: linkCount))
        opened = true
    }

    deinit { op_free(stream) }

    func next() throws -> AVAudioPCMBuffer? {
        guard remainingOutputFrames > 0 else { return nil }
        let target = AVAudioFrameCount(min(Int64(outputFormat.sampleRate / 2), remainingOutputFrames))
        let result: AVAudioPCMBuffer?
        if let converter {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: target) else {
                throw LibraryError.unsupportedAudio
            }
            var failure: NSError?
            let status = converter.convert(to: buffer, error: &failure) { [self] packets, status in
                do {
                    if let pcm = try readNative(frames: min(packets, 24_000)) {
                        status.pointee = .haveData
                        return pcm
                    }
                } catch {
                    conversionFailure = error
                }
                status.pointee = .endOfStream
                return nil
            }
            if let error = conversionFailure ?? failure { throw error }
            guard status != .error else { throw LibraryError.unsupportedAudio }
            result = buffer.frameLength > 0 ? buffer : nil
        } else {
            result = try readNative(frames: target)
        }
        guard let result else {
            throw PlaybackFailure.invalidData(reason: "Opus ended before its declared PCM length.")
        }
        remainingOutputFrames -= Int64(result.frameLength)
        return result
    }

    private func readNative(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        let channels = Int(nativeFormat.channelCount)
        var samples = [Float](repeating: 0, count: Int(frames) * channels)
        var offset = 0
        while offset < Int(frames) {
            let read = samples.withUnsafeMutableBufferPointer { samples in
                let start = samples.baseAddress!.advanced(by: offset * channels)
                let available = Int32(samples.count - offset * channels)
                if downmix { return op_read_float_stereo(stream, start, available) }
                return op_read_float(stream, start, available, nil)
            }
            if read < 0 { throw input.failure ?? OpusStatus(code: read) }
            if read == 0 { break }
            offset += Int(read)
        }
        guard offset > 0 else { return nil }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: nativeFormat, frameCapacity: AVAudioFrameCount(offset)),
              let planes = pcm.floatChannelData else { throw LibraryError.unsupportedAudio }
        pcm.frameLength = AVAudioFrameCount(offset)
        for channel in 0..<channels {
            for frame in 0..<offset { planes[channel][frame] = samples[frame * channels + channel] }
        }
        return pcm
    }

    private static func tag(_ name: String, in tags: UnsafePointer<OpusTags>) -> String? {
        opus_tags_query(tags, name, 0).flatMap(String.init(validatingCString:))
    }

    private static func loudness(_ stream: OpaquePointer, links: Int32) -> TrackLoudness {
        func agreedGain(_ query: (UnsafePointer<OpusTags>, UnsafeMutablePointer<Int32>) -> Int32) -> TrackLoudness.Gain? {
            var first: Int32?
            for index in 0..<links {
                guard let tags = op_tags(stream, index) else { return nil }
                var value: Int32 = 0
                guard query(tags, &value) == 0, first == nil || first == value else { return nil }
                first = value
            }
            return first.map { TrackLoudness.Gain(decibels: Double($0) / 256) }
        }

        return TrackLoudness(reference: .opusR128, source: .opusTags,
            track: agreedGain(opus_tags_get_track_gain), album: agreedGain(opus_tags_get_album_gain),
            decoderAppliesHeaderGain: true)
    }
}

private struct OpusStatus: LocalizedError {
    let code: Int32
    var errorDescription: String? { "Opus decoding failed (\(code))." }
}
