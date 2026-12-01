import Foundation

struct LocalImport: Sendable {
    private let root: URL
    private let staging: URL
    private let names: [String]

    @concurrent static func prepare(_ urls: [URL], in root: URL) async throws -> Self {
        guard !urls.isEmpty, urls.allSatisfy(AudioTypes.supports) else { throw LibraryError.unsupportedAudio }
        let staged = Self(root: root, staging: root.appending(component: ".import-\(UUID())"),
                          names: urls.map(\.lastPathComponent))
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: staged.staging, withIntermediateDirectories: true)
            for (index, url) in urls.enumerated() {
                try Task.checkCancellation()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw LibraryError.unsupportedAudio
                }
                try manager.copyItem(at: url, to: staged.stagedFile(at: index))
            }
            try Task.checkCancellation()
            return staged
        } catch {
            staged.discard()
            throw error
        }
    }

    func publish() throws -> [URL] {
        try Task.checkCancellation()
        let manager = FileManager.default
        var published: [URL] = []
        do {
            for (index, name) in names.enumerated() {
                var destination = root.appending(component: name)
                if manager.fileExists(atPath: destination.path) {
                    let name = destination.deletingPathExtension().lastPathComponent
                    destination = root.appending(component: name + "-\(UUID().uuidString.prefix(8))")
                        .appendingPathExtension(destination.pathExtension)
                }
                try manager.moveItem(at: stagedFile(at: index), to: destination)
                published.append(destination)
            }
            return published
        } catch {
            Self.remove(published)
            throw error
        }
    }

    func discard() { Self.remove([staging]) }

    static func remove(_ files: [URL]) {
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    private func stagedFile(at index: Int) -> URL { staging.appending(component: String(index)) }
}
