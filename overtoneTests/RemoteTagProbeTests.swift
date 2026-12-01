import Foundation
import Testing
import OvertoneCore
@testable import overtone

struct RemoteTagProbeTests {
    @Test(arguments: [true, false])
    func flacSkipsPictureOnEitherSideOfComments(pictureFirst: Bool) async throws {
        let comment = Data([0, 0, 0, 0, 1, 0, 0, 0]) + le32(15) + Data("TITLE=测试曲".utf8)
        let picture = Data(repeating: 0, count: 200_000)
        let data = Data("fLaC".utf8) + block(0, Data(repeating: 0, count: 34)) +
            (pictureFirst ? block(6, picture) + block(132, comment) : block(4, comment) + block(134, picture))
        let input = RangeInput(data)
        let result = try await read(input)
        #expect(result.completeness == .complete)
        #expect(try tags(result).title == "测试曲")
        let requests = await input.ranges
        #expect(requests.count <= 2)
        #expect(requests.reduce(0) { $0 + $1.count } <= 8_192)
    }

    @Test func id3PreservesVerifiedTitleWhenFlagsOrBudgetBlockOtherFrames() async throws {
        let name = frame("TIT2", Data([0]) + Data("Before".utf8))
        let cover = frame("APIC", Data(repeating: 0, count: 180_000))
        let artist = frame("TPE1", Data([0]) + Data("Unavailable".utf8), flags: 128)
        let length = name.count + cover.count + artist.count
        let header = Data("ID3".utf8) + Data([3, 0, 0]) + Data([21, 14, 7, 0].map { UInt8((length >> $0) & 127) })
        let bytes = header + name + cover + artist
        let flagged = try await read(RangeInput(bytes))
        #expect(flagged.completeness == .partial)
        #expect(flagged.reason == .unsupportedFlags)
        #expect(try tags(flagged) == ProbedTags(title: "Before"))

        let limitedInput = RangeInput(bytes)
        let limited = try await read(limitedInput, budget: ProbeBudget(maxPayloadBytes: 1_024, maxRequests: 1))
        #expect(limited.completeness == .partial)
        #expect(limited.reason == .budget)
        #expect(try tags(limited).title == "Before")
        #expect(await limitedInput.ranges == [0..<1_024])

        let cached = RangeResponse(data: Data(bytes.prefix(64)), total: Int64(bytes.count), etag: "\"v1\"")
        let reused = try await RemoteTagProbe.readAvailable(cached, revision: "\"v1\"")
        #expect(reused.reason == .budget)
        #expect(reused.payloadBudget == 0)
        #expect(try tags(reused).title == "Before")
    }

    @Test func mp4WalksExtendedSizesAndSkipsArtworkInTailMetadata() async throws {
        let ftyp = box("ftyp", Data("M4A ".utf8) + Data(repeating: 0, count: 8))
        let audio = box("mdat", Data(repeating: 0, count: 200_000), extended: true)
        let cover = box("covr", Data(repeating: 0, count: 200_000))
        let title = box("©nam", box("data", be(1, bytes: 4) + be(0, bytes: 4) + Data("In the tail".utf8)))
        let metadata = box("moov", box("udta", box("meta", be(0, bytes: 4) + box("ilst", cover + title))), extended: true)

        let input = RangeInput(ftyp + audio + metadata)
        let result = try await read(input)
        #expect(result.completeness == .complete)
        #expect(try tags(result).title == "In the tail")
        let ranges = await input.ranges
        #expect(ranges.count == 3)
        #expect(ranges.reduce(0) { $0 + $1.count } < 40_960)

        let malformed = try await read(RangeInput(ftyp + be(1, bytes: 4) + Data("mdat".utf8) + be(UInt64.max, bytes: 8)))
        #expect(malformed.reason == .malformed)
    }

    private func read(_ input: RangeInput, budget: ProbeBudget = ProbeBudget()) async throws -> MetadataProbeResult {
        try await RemoteTagProbe.read(revision: "\"v1\"", budget: budget) { range, _ in
            await input.read(range)
        }
    }

    private func tags(_ result: MetadataProbeResult) throws -> ProbedTags {
        try JSONDecoder().decode(ProbedTags.self, from: result.verifiedFieldsJSON)
    }

    private func block(_ type: UInt8, _ data: Data) -> Data {
        Data([type]) + be(UInt64(data.count), bytes: 3) + data
    }

    private func frame(_ id: String, _ data: Data, flags: UInt8 = 0) -> Data {
        Data(id.utf8) + be(UInt64(data.count), bytes: 4) + Data([0, flags]) + data
    }

    private func box(_ name: String, _ data: Data, extended: Bool = false) -> Data {
        let type = Data(name.unicodeScalars.map { UInt8($0.value) })
        if extended { return be(1, bytes: 4) + type + be(UInt64(data.count + 16), bytes: 8) + data }
        return be(UInt64(data.count + 8), bytes: 4) + type + data
    }

    private func le32(_ value: UInt64) -> Data { Data(be(value, bytes: 4).reversed()) }

    private func be(_ value: UInt64, bytes: Int) -> Data {
        Data((0..<bytes).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
}

private actor RangeInput {
    let data: Data
    private(set) var ranges: [Range<Int64>] = []

    init(_ data: Data) { self.data = data }

    func read(_ range: Range<Int64>) -> RangeResponse {
        ranges.append(range)
        let slice = Int(range.lowerBound)..<min(data.count, Int(range.upperBound))
        return RangeResponse(data: data.subdata(in: slice), total: Int64(data.count), etag: "\"v1\"")
    }
}
