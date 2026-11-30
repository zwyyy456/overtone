import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct TrackArtwork: Codable, Sendable {
    struct Tint: Codable, Sendable {
        let red: Double
        let green: Double
        let blue: Double
    }

    let hash: String
    let tint: Tint?

    func originalName() -> String { hash + ".original" }
    func thumbnailName(at pixels: Int) -> String { "\(hash)-\(pixels)-v1.png" }
}

actor ArtworkStore {
    static func pixelBucket(for pixels: Int) -> Int {
        [160, 320, 768, 1_024, 1_536].first(where: { $0 >= pixels }) ?? 1_536
    }

    let directory: URL

    init(directory: URL) { self.directory = directory }

    func store(_ bytes: Data, pixels: Int) throws -> TrackArtwork? {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = Self.thumbnail(from: source, pixels: pixels)
        else { return nil }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let tint = Self.thumbnail(from: source, pixels: 64).flatMap(Self.tint)
        let artwork = TrackArtwork(hash: hash, tint: tint)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write(bytes, as: artwork.originalName())
        try write(image, as: artwork.thumbnailName(at: pixels))
        if pixels != 160 {
            if let small = Self.thumbnail(from: source, pixels: 160) { try write(small, as: artwork.thumbnailName(at: 160)) }
        }
        return artwork
    }

    func createThumbnail(for cached: TrackArtwork, pixels: Int) throws -> Bool {
        let original = directory.appending(component: cached.originalName())
        guard let source = CGImageSourceCreateWithURL(original as CFURL, nil),
              let image = Self.thumbnail(from: source, pixels: pixels) else { return false }
        try write(image, as: cached.thumbnailName(at: pixels))
        return true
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
