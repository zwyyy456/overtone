import AudioToolbox
import AVFoundation
import Foundation
import Synchronization

actor MP3StreamDecoder {
    private static let chunkSize = 4_096
    private static let formatProbeBytes = 256 * 1_024
    private let session: URLSession
    private let end: Mutex<(@Sendable () -> Void)?>
    private var bytes: URLSession.AsyncBytes.Iterator?
    private var parser: MP3PacketParser?
    private var converter: AVAudioConverter?
    private var output: AVAudioFormat?
    private var inputFormat: AudioStreamBasicDescription?
    private var reachedEnd = false

    init(session: URLSession, end: @escaping @Sendable () -> Void) {
        self.session = session
        self.end = Mutex(end)
    }

    nonisolated func cancel() {
        let finish = end.withLock { callback in
            defer { callback = nil }
            return callback
        }
        guard let finish else { return }
        session.invalidateAndCancel()
        finish()
    }

    deinit { cancel() }

    func open(_ request: URLRequest, duration: TimeInterval) async throws -> FileDecoder.Format {
        var opened = false
        defer { if !opened { cancel() } }
        let (body, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              let mime = response.mimeType, ["audio/mpeg", "audio/mp3", "application/octet-stream"].contains(mime) else {
            body.task.cancel()
            throw LibraryError.invalidResponse
        }
        bytes = body.makeAsyncIterator()
        let parser = try MP3PacketParser()
        self.parser = parser
        for _ in stride(from: 0, to: Self.formatProbeBytes, by: Self.chunkSize) {
            guard parser.format == nil, !reachedEnd else { break }
            try await readPackets(into: parser)
        }
        guard let input = parser.format, input.streamDescription.pointee.mFormatID == kAudioFormatMPEGLayer3,
              let output = AVAudioFormat(standardFormatWithSampleRate: input.sampleRate, channels: input.channelCount),
              let converter = AVAudioConverter(from: input, to: output)
        else { throw LibraryError.unsupportedAudio }
        self.output = output
        inputFormat = input.streamDescription.pointee
        self.converter = converter
        opened = true
        return FileDecoder.Format(sampleRate: output.sampleRate, channels: output.channelCount,
                                  duration: duration, sourceSampleRate: input.sampleRate, codec: "MP3")
    }

    func next() async throws -> sending AVAudioPCMBuffer? {
        guard let parser, let converter, let output, let inputFormat else { throw LibraryError.unsupportedAudio }
        while true {
            try Task.checkCancellation()
            if parser.packets == nil, !reachedEnd { try await readPackets(into: parser) }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(output.sampleRate / 2))
            else { throw LibraryError.unsupportedAudio }
            let input = MP3ConverterInput(parser.takePackets())
            let reachedEnd = reachedEnd
            var error: NSError?
            let status = converter.convert(to: buffer, error: &error) { _, status in
                if let packets = input.takePackets() {
                    status.pointee = .haveData
                    return packets.buffer(format: inputFormat)
                }
                status.pointee = reachedEnd ? .endOfStream : .noDataNow
                return nil
            }
            guard status != .error else { throw (error as (any Error)?) ?? LibraryError.unsupportedAudio }
            if buffer.frameLength > 0 { return buffer }
            if status == .endOfStream { return nil }
        }
    }

    private func readPackets(into parser: MP3PacketParser) async throws {
        guard var iterator = bytes else { return }
        var chunk = Data()
        chunk.reserveCapacity(Self.chunkSize)
        while chunk.count < Self.chunkSize {
            guard let byte = try await iterator.next() else {
                reachedEnd = true
                break
            }
            chunk.append(byte)
        }
        bytes = iterator
        try Task.checkCancellation()
        if !chunk.isEmpty { try parser.parse(chunk) }
    }
}

private final class MP3ConverterInput: Sendable {
    private let value: Mutex<MP3Packets?>

    init(_ packets: MP3Packets?) { value = Mutex(packets) }

    func takePackets() -> MP3Packets? {
        value.withLock { packets in
            defer { packets = nil }
            return packets
        }
    }
}

private struct MP3Packets: Sendable {
    var data = Data()
    var descriptions: [AudioStreamPacketDescription] = []

    func buffer(format: AudioStreamBasicDescription) -> AVAudioCompressedBuffer {
        var description = format
        let input = AVAudioFormat(streamDescription: &description)!
        let packets = AVAudioCompressedBuffer(format: input, packetCapacity: AVAudioPacketCount(descriptions.count),
                                              maximumPacketSize: 1_441)
        packets.packetCount = AVAudioPacketCount(descriptions.count)
        packets.byteLength = UInt32(data.count)
        data.copyBytes(to: packets.data.assumingMemoryBound(to: UInt8.self), count: data.count)
        descriptions.withUnsafeBufferPointer { source in
            packets.packetDescriptions?.update(from: source.baseAddress!, count: source.count)
        }
        return packets
    }
}

// The decoder owns this parser. AudioFileStream calls these callbacks within parse.
private final class MP3PacketParser {
    private var stream: AudioFileStreamID?
    private(set) var format: AVAudioFormat?
    private(set) var packets: MP3Packets?
    private var failed = false

    init() throws {
        let status = AudioFileStreamOpen(Unmanaged.passUnretained(self).toOpaque(), { pointer, stream, property, _ in
            if property == kAudioFileStreamProperty_DataFormat {
                let parser = Unmanaged<MP3PacketParser>.fromOpaque(pointer).takeUnretainedValue()
                var description = AudioStreamBasicDescription()
                var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                if AudioFileStreamGetProperty(stream, property, &size, &description) == noErr {
                    parser.format = AVAudioFormat(streamDescription: &description)
                }
            }
        }, { pointer, byteCount, packetCount, audio, descriptions in
            let parser = Unmanaged<MP3PacketParser>.fromOpaque(pointer).takeUnretainedValue()
            parser.receive(audio, bytes: byteCount, count: packetCount, descriptions: descriptions)
        }, kAudioFileMP3Type, &stream)
        guard status == noErr else { throw LibraryError.unsupportedAudio }
    }

    deinit { if let stream { AudioFileStreamClose(stream) } }

    func parse(_ data: Data) throws {
        guard let stream else { throw LibraryError.unsupportedAudio }
        let status = data.withUnsafeBytes {
            AudioFileStreamParseBytes(stream, UInt32(data.count), $0.baseAddress!, [])
        }
        guard status == noErr, !failed else { throw LibraryError.unsupportedAudio }
    }

    func takePackets() -> MP3Packets? {
        defer { packets = nil }
        return packets
    }

    private func receive(_ audio: UnsafeRawPointer, bytes: UInt32, count: UInt32,
                         descriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?) {
        guard count > 0, bytes > 0 else { return }
        guard let descriptions else { failed = true; return }

        // A parse call consumes at most 4 KiB plus the partial MP3 frame retained by AudioFileStream.
        var batch = packets ?? MP3Packets()
        guard batch.descriptions.count + Int(count) <= 256, batch.data.count + Int(bytes) <= 8_192
        else { failed = true; return }
        let start = batch.data.count
        batch.data.append(audio.assumingMemoryBound(to: UInt8.self), count: Int(bytes))
        for index in 0..<Int(count) {
            var description = descriptions[index]
            description.mStartOffset += Int64(start)
            batch.descriptions.append(description)
        }
        packets = batch
    }
}
