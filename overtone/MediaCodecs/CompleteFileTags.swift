import Foundation
import OvertoneTagLib

struct CompleteFileTags {
    private var values: [String: [String]]
    let duration: Double?

    var artists: [String] { values["ARTIST"] ?? [] }
    var lyrics: String? { values["LYRICS"]?.first }

    var tags: ProbedTags {
        var tags = ProbedTags()
        for (key, entries) in values { tags.set(key, entries.first) }
        return tags
    }

    static func read(_ url: URL, readDuration: Bool = false) -> Self? {
        guard let file = url.withUnsafeFileSystemRepresentation({ overtone_tags_open($0, readDuration) })
        else { return nil }
        defer { overtone_tags_close(file) }
        var values: [String: [String]] = [:]
        withUnsafeMutablePointer(to: &values) { values in
            overtone_tags_text(file, { context, key, value in
                guard let context, let key, let value, let text = String(validatingCString: value)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
                context.assumingMemoryBound(to: [String: [String]].self).pointee[String(cString: key), default: []].append(text)
            }, values)
        }
        let duration = overtone_tags_duration(file)
        return Self(values: values, duration: duration > 0 ? duration : nil)
    }

    static func artwork(_ url: URL) -> (recognized: Bool, image: Data?) {
        guard let file = url.withUnsafeFileSystemRepresentation({ overtone_tags_open($0, false) }) else { return (false, nil) }
        defer { overtone_tags_close(file) }
        var result: Data?
        withUnsafeMutablePointer(to: &result) { result in
            overtone_tags_artwork(file, 20 * 1_024 * 1_024, { context, bytes, size in
                guard let context, let bytes else { return }
                context.assumingMemoryBound(to: Data?.self).pointee = Data(bytes: bytes, count: size)
            }, result)
        }
        return (true, result)
    }
}
