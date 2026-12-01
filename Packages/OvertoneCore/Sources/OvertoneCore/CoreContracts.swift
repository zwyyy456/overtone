import Foundation

public enum SourceKind: String, Codable, Sendable {
    case local
    case webDAV = "webdav"
    case plex
    case appleMusic = "apple_music"
}

public struct SourceItemRef: Hashable, Codable, Sendable {
    public let sourceID: UUID
    public let namespace: String
    public let remoteID: String
    public init(sourceID: UUID, namespace: String, remoteID: String) {
        self.sourceID = sourceID
        self.namespace = namespace
        self.remoteID = remoteID
    }
}

public struct TrackSnapshot: Hashable, Codable, Sendable {
    public let title: String
    public let artists: [String]
    public let album: String?
    public let duration: TimeInterval?
    public init(title: String, artists: [String], album: String? = nil, duration: TimeInterval? = nil) {
        self.title = title; self.artists = artists; self.album = album; self.duration = duration
    }
}

public struct UnifiedTrack: Identifiable, Sendable {
    public let id: UUID // Local logical-track UUID; not a portable cloud song ID.
    public let display: TrackSnapshot
    public let variants: [SourceItemRef]
    public init(id: UUID, display: TrackSnapshot, variants: [SourceItemRef]) {
        self.id = id; self.display = display; self.variants = variants
    }
}
public struct UnifiedAlbum: Identifiable, Sendable {
    public let id: String // Stable provider-scoped collection key, not title alone.
    public let title: String
    public let albumArtists: [String]
    public let trackCount: Int
    public init(id: String, title: String, albumArtists: [String], trackCount: Int) {
        self.id = id; self.title = title; self.albumArtists = albumArtists; self.trackCount = trackCount
    }
}
public struct UnifiedArtist: Identifiable, Sendable {
    public let id: String
    public let name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}
public struct UnifiedPlaylist: Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let itemCount: Int
    public init(id: UUID, title: String, itemCount: Int) {
        self.id = id; self.title = title; self.itemCount = itemCount
    }
}

public struct ProviderCapabilities: OptionSet, Sendable {
    public let rawValue: UInt64
    public init(rawValue: UInt64) { self.rawValue = rawValue }
    public static let authoritativeFullScan = Self(rawValue: 1 << 0)
    public static let incrementalChanges = Self(rawValue: 1 << 1)
    public static let randomAccessBytes = Self(rawValue: 1 << 2)
    public static let originalDownload = Self(rawValue: 1 << 3)
    public static let sequentialTranscode = Self(rawValue: 1 << 4)
    public static let protectedSystemPlayback = Self(rawValue: 1 << 5)
    public static let progressReporting = Self(rawValue: 1 << 6)
}

public struct ScanRequest: Sendable {
    public enum Mode: Sendable { case full, delta }
    public let sourceID: UUID
    public let scopeKey: String
    public let mode: Mode
    public let cursor: Data?
    public let limit: Int
    public init(sourceID: UUID, scopeKey: String, mode: Mode, cursor: Data?, limit: Int) {
        self.sourceID = sourceID; self.scopeKey = scopeKey; self.mode = mode
        self.cursor = cursor; self.limit = limit
    }
}
public struct SourceTrackSnapshot: Sendable {
    public let reference: SourceItemRef
    public let display: TrackSnapshot
    public let providerRevision: String?
    public let metadataJSON: Data // Validated JSON bytes, never Any or credentials.
    public init(reference: SourceItemRef, display: TrackSnapshot, providerRevision: String?, metadataJSON: Data) {
        self.reference = reference; self.display = display
        self.providerRevision = providerRevision; self.metadataJSON = metadataJSON
    }
}
public struct ScanPage: Sendable {
    public enum Completion: Sendable {
        case morePages
        case completeFullScope
        case completeDelta
    }
    public let items: [SourceTrackSnapshot]
    public let explicitDeletions: [SourceItemRef]
    public let nextCursor: Data?
    public let completion: Completion
    public init(items: [SourceTrackSnapshot], explicitDeletions: [SourceItemRef], nextCursor: Data?, completion: Completion) {
        self.items = items; self.explicitDeletions = explicitDeletions
        self.nextCursor = nextCursor; self.completion = completion
    }
}

public enum NativeTransport: Sendable {
    case randomAccess // file semantics: known size and absolute reads
    case sequentialTranscode // no assumed length or byte seeking
}
public struct NativeAssetDescriptor: Sendable {
    public let reference: SourceItemRef
    public let assetRevisionID: UUID
    public let representationKey: String
    public let resourceHandle: UUID // Ephemeral registry handle, not a persisted signed URL.
    public let transport: NativeTransport
    public init(reference: SourceItemRef, assetRevisionID: UUID, representationKey: String,
                resourceHandle: UUID, transport: NativeTransport) {
        self.reference = reference; self.assetRevisionID = assetRevisionID
        self.representationKey = representationKey; self.resourceHandle = resourceHandle
        self.transport = transport
    }
}
public struct MusicKitItemDescriptor: Sendable {
    public let reference: SourceItemRef
    public let musicItemID: String
    public let storefrontHint: String?
    public init(reference: SourceItemRef, musicItemID: String, storefrontHint: String? = nil) {
        self.reference = reference; self.musicItemID = musicItemID; self.storefrontHint = storefrontHint
    }
}
public enum PlaybackPlan: Sendable {
    case native(NativeAssetDescriptor)
    case appleMusic(MusicKitItemDescriptor)
}
public enum ResolvePurpose: Sendable { case playback, explicitOfflineDownload }

public protocol MusicSourceProvider: Sendable {
    // Capabilities depend on the bound source/account/server, not only provider kind.
    func capabilities(sourceID: UUID) async throws -> ProviderCapabilities
    func scanScopes() async throws -> [String]
    func scanPage(_ request: ScanRequest) async throws -> ScanPage
    func resolve(_ reference: SourceItemRef, purpose: ResolvePurpose) async throws -> PlaybackPlan
}

public extension MusicSourceProvider {
    func scanScopes() async throws -> [String] { ["library"] }
}

public enum PlaybackFailure: Error, Sendable {
    case needsAuthorization(sourceID: UUID)
    case unavailable(reference: SourceItemRef)
    case unsupportedRepresentation
    case contentChanged
    case invalidData(reason: String)
    case network(code: String, retryable: Bool)
    case cancelled
}

public struct QueueEntry: Identifiable, Codable, Sendable {
    public let id: UUID // A new UUID for EACH occurrence, including repeated songs.
    public let reference: SourceItemRef
    public let display: TrackSnapshot
    public init(id: UUID = UUID(), reference: SourceItemRef, display: TrackSnapshot) {
        self.id = id; self.reference = reference; self.display = display
    }
}
public enum EngineKind: String, Sendable { case native, appleMusic }
public enum PlaybackIntent: Sendable { case play, pause }
public enum PlaybackPhase: Sendable {
    case idle, resolving, preparing, playing, paused, buffering, seeking, switching, interrupted, failed
}
public struct PlaybackContext: Hashable, Sendable {
    public let generation: UInt64
    public let batchID: UUID
    public init(generation: UInt64, batchID: UUID) {
        self.generation = generation; self.batchID = batchID
    }
}
public struct PreparedEntry: Sendable {
    public let queueEntry: QueueEntry
    public let plan: PlaybackPlan
    public init(queueEntry: QueueEntry, plan: PlaybackPlan) {
        self.queueEntry = queueEntry; self.plan = plan
    }
}
public struct EngineBatch: Sendable {
    public let kind: EngineKind
    public let entries: [PreparedEntry] // Bounded same-engine window; never crosses a source-engine boundary.
    public let initialPosition: TimeInterval
    public init(kind: EngineKind, entries: [PreparedEntry], initialPosition: TimeInterval = 0) {
        self.kind = kind; self.entries = entries; self.initialPosition = initialPosition
    }
}
public struct EngineEvent: Sendable {
    public enum Payload: Sendable {
        case phase(PlaybackPhase)
        case position(entryID: UUID, seconds: TimeInterval)
        case entryBecameCurrent(UUID)
        case entryEnded(UUID)
        // A failed prefetched next item must not be confused with the active item.
        // nil is reserved for a failure of the whole engine.
        case failed(entryID: UUID?, failure: PlaybackFailure)
    }
    public let context: PlaybackContext
    public let payload: Payload
    public init(context: PlaybackContext, payload: Payload) {
        self.context = context; self.payload = payload
    }
}

@MainActor
public protocol PlaybackEngine: AnyObject {
    var kind: EngineKind { get }
    var events: AsyncStream<EngineEvent> { get } // One long-lived consumer: Coordinator.
    // MusicKit preparation may activate audio: only after control handoff.
    func prepare(_ batch: EngineBatch, context: PlaybackContext) async throws
    func append(_ entries: [PreparedEntry], context: PlaybackContext) async throws
    func play(context: PlaybackContext) async throws
    func pause(context: PlaybackContext) async
    func seek(to seconds: TimeInterval, context: PlaybackContext) async throws
    func stop(context: PlaybackContext) async
}

public struct ScheduledSegment: Sendable {
    public let entryID: UUID
    public let context: PlaybackContext
    public let playerStartFrame: Int64
    public let mediaStartTime: TimeInterval
    public let frameCount: Int64
    public let playerSampleRate: Double
    public init(entryID: UUID, context: PlaybackContext, playerStartFrame: Int64,
                mediaStartTime: TimeInterval, frameCount: Int64, playerSampleRate: Double) {
        self.entryID = entryID; self.context = context; self.playerStartFrame = playerStartFrame
        self.mediaStartTime = mediaStartTime; self.frameCount = frameCount
        self.playerSampleRate = playerSampleRate
    }
}

// The implementation must be thread-safe for cancel() while read() is blocked.
// read() executes ONLY on a decoder worker, never on a render/cooperative thread.
public protocol BlockingByteSource: AnyObject, Sendable {
    var completeLength: Int64 { get }
    func read(at offset: Int64, count: Int) throws -> Data
    func cancel()
}

public struct ProbeBudget: Sendable {
    public let maxPayloadBytes: Int
    public let maxRequests: Int
    public let maxRedirectsPerRequest: Int
    public let timeout: TimeInterval
    public init(maxPayloadBytes: Int = 131_072, maxRequests: Int = 4,
                maxRedirectsPerRequest: Int = 3, timeout: TimeInterval = 15) {
        self.maxPayloadBytes = maxPayloadBytes; self.maxRequests = maxRequests
        self.maxRedirectsPerRequest = maxRedirectsPerRequest; self.timeout = timeout
    }
}
public struct MetadataProbeResult: Codable, Sendable {
    public enum Completeness: String, Codable, Sendable { case complete, partial, unsupported }
    public enum Reason: String, Codable, Sendable { case budget, unsupportedFlags, noRange, malformed }
    public let verifiedFieldsJSON: Data
    public let contentRevision: String
    public let completeness: Completeness
    public let reason: Reason?
    public let payloadBudget: Int?
    public init(verifiedFieldsJSON: Data, contentRevision: String, completeness: Completeness,
                reason: Reason?, payloadBudget: Int? = nil) {
        self.verifiedFieldsJSON = verifiedFieldsJSON; self.contentRevision = contentRevision
        self.completeness = completeness; self.reason = reason
        self.payloadBudget = payloadBudget
    }
}

public enum NowPlayingAuthority: Sendable { case none, nativeApplication, musicKit }
// Authority is an application policy, NOT a claim of an atomic OS ownership API.
