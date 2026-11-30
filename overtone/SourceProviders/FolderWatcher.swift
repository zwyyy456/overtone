#if os(macOS)
import CoreServices
import Foundation

@MainActor
final class FolderWatcher {
    let bookmark: Data
    private let root: URL
    private let handler: () -> Void
    private var stream: FSEventStreamRef?

    init?(bookmark: Data, handler: @escaping () -> Void) {
        guard let root = try? LocalSource.resolveBookmark(bookmark),
              root.startAccessingSecurityScopedResource() else { return nil }
        self.bookmark = bookmark
        self.root = root
        self.handler = handler
        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        guard let stream = FSEventStreamCreate(
            nil, { _, info, _, _, _, _ in
                guard let info else { return }
                let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
                MainActor.assumeIsolated { watcher.handler() }
            },
            &context, [root.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents)
        ) else {
            root.stopAccessingSecurityScopedResource()
            return nil
        }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            root.stopAccessingSecurityScopedResource()
            return nil
        }
        self.stream = stream
    }

    isolated deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            root.stopAccessingSecurityScopedResource()
        }
    }
}
#endif
