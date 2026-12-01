import Foundation
import OvertoneCore

struct CloudStamp: Codable, Sendable, Comparable {
    let counter: Int64
    let device: UUID

    static let legacy = Self(counter: 0, device: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)))

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.counter != rhs.counter { return lhs.counter < rhs.counter }
        return lhs.device.uuidString < rhs.device.uuidString
    }
}

struct CloudField<Value: Codable & Equatable & Sendable>: Codable, Sendable, Equatable {
    let value: Value
    let version: CloudStamp
}

struct CloudTextOverride: Codable, Sendable, Equatable {
    enum Mode: String, Codable, Sendable { case set, inherit, clear }
    let mode: Mode
    let value: String?
    let version: CloudStamp
}

struct CloudKey: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case source
        case asset = "user_asset"
        case playlist
        case item = "playlist_item"
    }

    let kind: Kind
    let id: UUID

    var name: String { "\(kind.rawValue):\(id.uuidString)" }

    init(_ kind: Kind, _ id: UUID) {
        self.kind = kind
        self.id = id
    }

    init?(name: String) {
        let parts = name.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let kind = Kind(rawValue: String(parts[0])),
              let id = UUID(uuidString: String(parts[1])) else { return nil }
        self.init(kind, id)
    }
}

enum CloudRecord: Codable, Sendable, Equatable {
    struct Source: Codable, Sendable, Equatable {
        let id: UUID
        let kind: SourceKind
        var name: CloudField<String>
        var deletion: CloudStamp?
    }

    struct Asset: Codable, Sendable, Equatable {
        let id: UUID
        let reference: SourceItemRef
        var snapshot: CloudField<TrackSnapshot>?
        var favorite: CloudField<Bool>?
        var rating: CloudField<Int?>?
        var overrides: [String: CloudTextOverride]
        var deletion: CloudStamp?
    }

    struct Playlist: Codable, Sendable, Equatable {
        let id: UUID
        var title: CloudField<String>?
        var description: CloudField<String>?
        var deletion: CloudStamp?
    }

    struct Item: Codable, Sendable, Equatable {
        let id: UUID
        let playlistID: UUID
        let assetID: UUID
        let reference: SourceItemRef
        let snapshot: TrackSnapshot
        var position: CloudField<String>
        var deletion: CloudStamp?
    }

    case source(Source)
    case asset(Asset)
    case playlist(Playlist)
    case item(Item)

    var key: CloudKey {
        switch self {
        case let .source(value): CloudKey(.source, value.id)
        case let .asset(value): CloudKey(.asset, value.id)
        case let .playlist(value): CloudKey(.playlist, value.id)
        case let .item(value): CloudKey(.item, value.id)
        }
    }

    var stamps: [CloudStamp] {
        switch self {
        case let .source(value):
            return [value.name.version, value.deletion].compactMap { $0 }
        case let .asset(value):
            return [value.snapshot?.version, value.favorite?.version, value.rating?.version, value.deletion].compactMap { $0 }
                + value.overrides.values.map(\.version)
        case let .playlist(value):
            return [value.title?.version, value.description?.version, value.deletion].compactMap { $0 }
        case let .item(value):
            return [value.position.version, value.deletion].compactMap { $0 }
        }
    }

    func merging(_ remote: Self) throws -> Self {
        guard key == remote.key else { throw CloudStoreError.invalidRecord }
        switch (self, remote) {
        case (var .source(local), let .source(other)):
            guard local.kind == other.kind else { throw CloudStoreError.invalidRecord }
            local.name = newest(local.name, other.name, version: \.version)!
            local.deletion = newest(local.deletion, other.deletion, version: \.self)
            return .source(local)
        case (var .asset(local), let .asset(other)):
            guard local.reference == other.reference else { throw CloudStoreError.invalidRecord }
            local.snapshot = newest(local.snapshot, other.snapshot, version: \.version)
            local.favorite = newest(local.favorite, other.favorite, version: \.version)
            local.rating = newest(local.rating, other.rating, version: \.version)
            local.overrides.merge(other.overrides) { local, remote in
                local.version < remote.version ? remote : local
            }
            local.deletion = newest(local.deletion, other.deletion, version: \.self)
            return .asset(local)
        case (var .playlist(local), let .playlist(other)):
            local.title = newest(local.title, other.title, version: \.version)
            local.description = newest(local.description, other.description, version: \.version)
            local.deletion = newest(local.deletion, other.deletion, version: \.self)
            return .playlist(local)
        case (var .item(local), let .item(other)):
            guard local.playlistID == other.playlistID, local.assetID == other.assetID, local.reference == other.reference
            else { throw CloudStoreError.invalidRecord }
            local.position = newest(local.position, other.position, version: \.version)!
            local.deletion = newest(local.deletion, other.deletion, version: \.self)
            return .item(local)
        default:
            throw CloudStoreError.invalidRecord
        }
    }

    private func newest<T>(_ left: T?, _ right: T?, version: KeyPath<T, CloudStamp>) -> T? {
        guard let left else { return right }
        guard let right else { return left }
        return left[keyPath: version] < right[keyPath: version] ? right : left
    }
}

enum CloudStoreError: Error {
    case invalidRecord
}

struct CloudUpload: Sendable {
    let record: CloudRecord
    let revision: Int64
    let systemFields: Data?
}
