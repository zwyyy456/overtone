import AVFoundation
import Darwin
import Foundation

struct TrackFile: Sendable {
    let url: URL
    let root: URL

    func withAccess<T>(_ read: () throws -> T) rethrows -> T {
        let accessing = root.startAccessingSecurityScopedResource()
        defer { if accessing { root.stopAccessingSecurityScopedResource() } }
        return try read()
    }

    func revision() throws -> String {
        try withAccess { try Self.revision(at: url) }
    }

    // The caller holds any security-scoped access for the file.
    static func revision(at url: URL) throws -> String {
        var info = stat()
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            guard fstatat(AT_FDCWD, path, &info, 0) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):"
            + "\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
    }

    @concurrent func embeddedLyrics() async throws -> String? {
        let accessing = root.startAccessingSecurityScopedResource()
        defer { if accessing { root.stopAccessingSecurityScopedResource() } }
        if let metadata = CompleteFileTags.read(url) { return metadata.lyrics }
        return try await AVURLAsset(url: url).load(.lyrics)
    }

    func embeddedArtwork(isolation: isolated (any Actor)? = #isolation) async throws -> Data? {
        try Task.checkCancellation()
        let accessing = root.startAccessingSecurityScopedResource()
        defer { if accessing { root.stopAccessingSecurityScopedResource() } }
        let tags = CompleteFileTags.artwork(url)
        if tags.recognized { return tags.image }
        let items = try await AVURLAsset(url: url).load(.commonMetadata)
        let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first
        guard let bytes = try await item?.load(.dataValue), bytes.count <= 20 * 1_024 * 1_024 else { return nil }
        return bytes
    }

    func sidecarLyrics() throws -> String? {
        try withAccess {
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            for suffix in ["lrc", "txt"] {
                let sidecar = url.deletingPathExtension().appendingPathExtension(suffix)
                guard sidecar.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent() == parent,
                      let values = try? sidecar.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true, let size = values.fileSize, size <= 262_144
                else { continue }
                let data = try Data(contentsOf: sidecar)
                let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16)
                if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
            }
            return nil
        }
    }
}
