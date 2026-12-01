import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

final class TrackArtwork: Codable, Sendable {
    struct Tint: Codable, Sendable {
        let red: Double
        let green: Double
        let blue: Double
    }

    let hash: String
    let tint: Tint?

    init(hash: String, tint: Tint?) {
        self.hash = hash
        self.tint = tint
    }

    func originalName() -> String { hash + ".original" }
    func thumbnailName(at pixels: Int) -> String { "\(hash)-\(pixels)-v1.png" }
}

actor ArtworkStore {
    static func pixelBucket(for pixels: Int) -> Int {
        [160, 320, 768, 1_024, 1_536].first(where: { $0 >= pixels }) ?? 1_536
    }

    let directory: URL
    private let recentArtwork: NSCache<NSString, TrackArtwork> = {
        let cache = NSCache<NSString, TrackArtwork>()
        cache.countLimit = 512
        return cache
    }()

    init(directory: URL) { self.directory = directory }

    func storeEmbedded(from file: TrackFile, pixels: Int) async throws -> TrackArtwork? {
        guard let bytes = try await file.embeddedArtwork() else { return nil }
        return try store(bytes, pixels: pixels)
    }

    func store(_ bytes: Data, pixels: Int) throws -> TrackArtwork? {
        try Task.checkCancellation()
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        if let cached = recentArtwork.object(forKey: hash as NSString), exists(cached.originalName()),
           try createThumbnail(for: cached, pixels: pixels) { return cached }

        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
        let tint = Self.thumbnail(from: source, pixels: 64).flatMap(Self.tint)
        let artwork = TrackArtwork(hash: hash, tint: tint)
        let thumbnail = artwork.thumbnailName(at: pixels)
        let image: CGImage?
        if exists(thumbnail) {
            image = nil
        } else {
            guard let rendered = Self.thumbnail(from: source, pixels: pixels) else { return nil }
            image = rendered
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write(bytes, as: artwork.originalName())
        if let image { try write(image, as: thumbnail) }
        let listThumbnail = artwork.thumbnailName(at: 160)
        if pixels != 160, !exists(listThumbnail), let small = Self.thumbnail(from: source, pixels: 160) {
            try write(small, as: listThumbnail)
        }
        recentArtwork.setObject(artwork, forKey: hash as NSString)
        return artwork
    }

    func createThumbnail(for cached: TrackArtwork, pixels: Int) throws -> Bool {
        let thumbnail = cached.thumbnailName(at: pixels)
        if exists(thumbnail) { return true }
        try Task.checkCancellation()
        let original = directory.appending(component: cached.originalName())
        guard let source = CGImageSourceCreateWithURL(original as CFURL, nil),
              let image = Self.thumbnail(from: source, pixels: pixels) else { return false }
        try write(image, as: thumbnail)
        return true
    }

    private func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(component: name).path)
    }

    private func write(_ bytes: Data, as name: String) throws {
        let url = directory.appending(component: name)
        if !FileManager.default.fileExists(atPath: url.path) { try bytes.write(to: url, options: .atomic) }
    }

    private func write(_ image: CGImage, as name: String) throws {
        let url = directory.appending(component: name)
        if FileManager.default.fileExists(atPath: url.path) { return }
        let buffer = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
        else { throw LibraryError.invalidResponse }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw LibraryError.invalidResponse }
        try write(buffer as Data, as: name)
    }

    private static func thumbnail(from source: CGImageSource, pixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    private static func tint(_ image: CGImage) -> TrackArtwork.Tint? {
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var red = 0, green = 0, blue = 0, alpha = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            red += Int(pixels[offset])
            green += Int(pixels[offset + 1])
            blue += Int(pixels[offset + 2])
            alpha += Int(pixels[offset + 3])
        }
        guard alpha > 0 else { return nil }
        return TrackArtwork.Tint(red: Double(red) / Double(alpha), green: Double(green) / Double(alpha),
                                blue: Double(blue) / Double(alpha))
    }
}
