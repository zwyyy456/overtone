import AudioToolbox
import AVFoundation
import Foundation
import OvertoneCore

private final class CallbackSource {
    let bytes: any BlockingByteSource
    var failure: (any Error)?

    init(_ bytes: any BlockingByteSource) { self.bytes = bytes }
}

private struct AudioStatus: LocalizedError {
    let code: OSStatus
    var errorDescription: String? { "Audio decoding failed (\(code))." }
}

// AudioToolbox handles and callback state are owned by one serial decoder queue.
final class FileDecoder: @unchecked Sendable {
    struct Format: Sendable {
        let sampleRate: Double
        let channels: AVAudioChannelCount
        let duration: TimeInterval
        let sourceSampleRate: Double
        var sourceBitDepth: UInt32? = nil
        var codec: String? = nil
        var hasGaplessTiming = false
        var metadata: ProbedTags? = nil
        var loudness: TrackLoudness? = nil
    }

    static func seekPosition(_ seconds: Double, duration: Double) -> Double {
        min(max(0, seconds), max(0, duration - 0.01))
    }

    private let queue: DispatchQueue
    private let source: CallbackSource
    private var file: AudioFileID?
    private var decoder: ExtAudioFileRef?
    private var format: AVAudioFormat?
    private var opus: OpusFileDecoder?

    init(bytes: any BlockingByteSource, qos: DispatchQoS = .userInitiated) {
        source = CallbackSource(bytes)
        queue = DispatchQueue(label: "tech.hyperseek.overtone.decode", qos: qos)
    }

    func cancel() {
        source.bytes.cancel()
        queue.async { self.close() }
    }

    func open(at seconds: TimeInterval, processingSampleRate: Double? = nil) async throws -> Format {
        let detected = try await perform {
            let signature = try self.source.bytes.read(at: 0, count: 4)
            if signature == Data("OggS".utf8) {
                let opus = try OpusFileDecoder(bytes: self.source.bytes, seconds: seconds, outputRate: processingSampleRate)
                self.opus = opus
                return opus.format
            }
            let status = AudioFileOpenWithCallbacks(Unmanaged.passUnretained(self.source).toOpaque(), {
                pointer, offset, count, buffer, actual in
                let source = Unmanaged<CallbackSource>.fromOpaque(pointer).takeUnretainedValue()
                do {
                    let bytes = try source.bytes.read(at: offset, count: Int(count))
                    bytes.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: bytes.count)
                    actual.pointee = UInt32(bytes.count)
                    return noErr
                } catch {
                    source.failure = error
                    actual.pointee = 0
                    return kAudioFileUnspecifiedError
                }
            }, nil, { pointer in
                Unmanaged<CallbackSource>.fromOpaque(pointer).takeUnretainedValue().bytes.completeLength
            }, nil, 0, &self.file)
            try self.check(status)
            guard let file = self.file else { throw LibraryError.unsupportedAudio }
            try self.check(ExtAudioFileWrapAudioFileID(file, false, &self.decoder))
            guard let decoder = self.decoder else { throw LibraryError.unsupportedAudio }
            var input = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try self.check(ExtAudioFileGetProperty(decoder, kExtAudioFileProperty_FileDataFormat, &size, &input))
            let sampleRate = processingSampleRate ?? input.mSampleRate
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                             channels: input.mChannelsPerFrame)
            else { throw LibraryError.unsupportedAudio }
            self.format = format
            var output = format.streamDescription.pointee
            try self.check(ExtAudioFileSetProperty(decoder, kExtAudioFileProperty_ClientDataFormat,
                                                  UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &output))
            var length: Int64 = 0
            size = UInt32(MemoryLayout<Int64>.size)
            try self.check(ExtAudioFileGetProperty(decoder, kExtAudioFileProperty_FileLengthFrames, &size, &length))
            let duration = Double(length) / input.mSampleRate
            if seconds > 0 {
                let frame = Int64(Self.seekPosition(seconds, duration: duration) * input.mSampleRate)
                try self.check(ExtAudioFileSeek(decoder, frame))
            }
            let metadata = (self.source.bytes as? LocalBytes).flatMap { CompleteFileTags.read($0.url)?.tags }
            let codec: String?
            let timingKnown: Bool
            var bitDepth = input.mBitsPerChannel
            switch input.mFormatID {
            case kAudioFormatLinearPCM: (codec, timingKnown) = ("PCM", true)
            case kAudioFormatFLAC: (codec, timingKnown) = ("FLAC", true)
            case kAudioFormatAppleLossless:
                (codec, timingKnown) = ("ALAC", true)
                switch input.mFormatFlags {
                case kAppleLosslessFormatFlag_16BitSourceData: bitDepth = 16
                case kAppleLosslessFormatFlag_20BitSourceData: bitDepth = 20
                case kAppleLosslessFormatFlag_24BitSourceData: bitDepth = 24
                case kAppleLosslessFormatFlag_32BitSourceData: bitDepth = 32
                default: break
                }
            case kAudioFormatMPEGLayer3, kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2:
                codec = input.mFormatID == kAudioFormatMPEGLayer3 ? "MP3" : "AAC"
                var table = AudioFilePacketTableInfo()
                var tableSize = UInt32(MemoryLayout<AudioFilePacketTableInfo>.size)
                timingKnown = AudioFileGetProperty(file, kAudioFilePropertyPacketTableInfo, &tableSize, &table) == noErr
                    && table.mNumberValidFrames > 0
                try self.check(noErr)
            default: (codec, timingKnown) = (nil, false)
            }
            return Format(sampleRate: sampleRate, channels: input.mChannelsPerFrame, duration: duration,
                          sourceSampleRate: input.mSampleRate, sourceBitDepth: bitDepth > 0 ? bitDepth : nil,
                          codec: codec, hasGaplessTiming: timingKnown, metadata: metadata,
                          loudness: metadata?.replayGain?.profile)
        }
        try Task.checkCancellation()
        return detected
    }

    func next() async throws -> AVAudioPCMBuffer? {
        try await perform {
            if let opus = self.opus { return try opus.next() }
            guard let decoder = self.decoder, let format = self.format else { throw CancellationError() }
            var frames = AVAudioFrameCount(format.sampleRate / 2)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
            else { throw LibraryError.unsupportedAudio }
            buffer.frameLength = frames
            try self.check(ExtAudioFileRead(decoder, &frames, buffer.mutableAudioBufferList))
            guard frames > 0 else { return nil }
            buffer.frameLength = frames
            return buffer
        }
    }

    private func check(_ status: OSStatus) throws {
        if let failure = source.failure {
            source.failure = nil
            throw failure
        }
        if status != noErr { throw AudioStatus(code: status) }
    }

    private func perform<Value>(_ operation: @escaping @Sendable () throws -> sending Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try operation()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func close() {
        opus = nil
        if let decoder { ExtAudioFileDispose(decoder) }
        if let file { AudioFileClose(file) }
        decoder = nil
        file = nil
    }

    deinit {
        // Pending operations keep this object alive and finish before deinit.
        close()
    }
}
