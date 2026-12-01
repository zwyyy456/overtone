import Foundation

public struct LibraryQuery: Sendable {
    public enum Scope: Hashable, Sendable {
        case songs
        case source(UUID)
        case album(sourceID: UUID, key: String)
        case artist(sourceID: UUID, key: String)
        case favorites
        case playlist(UUID)
    }

    public let scope: Scope
    public let search: String
    public let offset: Int

    public init(scope: Scope, search: String = "", offset: Int = 0) {
        self.scope = scope
        self.search = search
        self.offset = offset
    }
}
