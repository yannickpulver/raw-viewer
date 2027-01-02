import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The stored previews of one year: `year-previews/<year>/s/<id>` (400 px) for the wall,
/// `l/<id>` (1000 px) for the large view, and `meta.json` with their sizes.
///
/// The small ones are JPEG, which decodes straight to a fraction of its size: a wall of tiny
/// photos loads 8 times as many per second as from WebP. The large ones are HEIC, half the space.
struct YearPreviews: Sendable {
    static let smallEdge = 400, largeEdge = 1000

    struct Entry: Equatable, Sendable {
        enum Source: String, Sendable {
            case lightroom, original
            /// Only a tiny one was to be had: the drive with the original was not connected.
            case small
            /// The original is gone, so it stays tiny.
            case tiny
        }
        /// Which edit it shows, see `YearBuilder.version`.
        var version: String
        var width: Int
        var height: Int
        var source: Source
    }

    let folder: URL
    fileprivate var metaFile: URL { folder.appendingPathComponent("meta.json") }

    static func years(in root: URL = AppPaths.yearPreviewsDirectory) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.count == 4 && Int($0) != nil }
            .filter { FileManager.default.fileExists(atPath: root.appendingPathComponent("\($0)/meta.json").path) }
            .sorted(by: >)
    }

    init(year: String, root: URL = AppPaths.yearPreviewsDirectory) {
        folder = root.appendingPathComponent(year, isDirectory: true)
    }

    /// `meta.json`: `{"<photo id>": [version, width, height, source]}`.
    func entries() -> [Int: Entry] {
        guard let data = try? Data(contentsOf: metaFile),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [String: [Any]] else { return [:] }
        var result: [Int: Entry] = [:]
        result.reserveCapacity(entries.count)
        for (key, value) in entries {
            guard let id = Int(key), value.count >= 4, let version = value[0] as? String,
                  let width = (value[1] as? NSNumber)?.intValue, let height = (value[2] as? NSNumber)?.intValue,
                  width > 0, height > 0 else { continue }
            result[id] = Entry(version: version, width: width, height: height,
                               source: (value[3] as? String).flatMap(Entry.Source.init) ?? .small)
        }
        return result
    }

    func save(_ entries: [Int: Entry]) throws {
        var json: [String: [Any]] = [:]
        json.reserveCapacity(entries.count)
        for (id, entry) in entries { json[String(id)] = [entry.version, entry.width, entry.height, entry.source.rawValue] }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: json).write(to: metaFile, options: .atomic)
    }

    /// Photo id → width / height.
    func aspects() -> [Int: Double] { entries().mapValues { Double($0.width) / Double($0.height) } }

    // MARK: - Images

    /// WebP is what the first previews were made as, before the app made them itself.
    private func source(_ id: Int, large: Bool) -> CGImageSource? {
        let file = folder.appendingPathComponent("\(large ? "l" : "s")/\(id)")
        for ext in [large ? "heic" : "jpg", "webp"] {
            let url = file.appendingPathExtension(ext)
            if access(url.path, R_OK) == 0, let source = CGImageSourceCreateWithURL(url as CFURL, nil) { return source }
        }
        return nil
    }

    func image(_ id: Int) -> CGImage? {
        source(id, large: true).flatMap { CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) }
    }

    /// The wall image, at most `edge` pixels.
    func thumbnail(_ id: Int, edge: Int) -> CGImage? {
        source(id, large: false).flatMap {
            CGImageSourceCreateThumbnailAtIndex($0, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                        kCGImageSourceThumbnailMaxPixelSize: edge,
                                                        kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
    }

    func write(_ image: CGImage, id: Int) throws {
        for (name, ext, type, edge, quality) in [("l", "heic", UTType.heic, Self.largeEdge, 0.5), ("s", "jpg", .jpeg, Self.smallEdge, 0.7)] {
            let folder = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard let scaled = Self.fit(image, edge: edge) else { throw CocoaError(.fileWriteUnknown) }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
            try data.write(to: folder.appendingPathComponent("\(id).\(ext)"), options: .atomic)
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(id).webp"))
        }
    }

    /// sRGB and at most `edge` pixels.
    private static func fit(_ image: CGImage, edge: Int) -> CGImage? {
        let scale = min(1, Double(edge) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded())), height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

/// What a year's tile on the start screen shows.
struct YearCover: @unchecked Sendable {
    let image: CGImage?
    let count: Int
    /// When the previews last changed, so an unchanged year is not read again.
    let changed: Date?

    /// `nil` when `known` is still right.
    static func load(_ name: String, year: YearCatalog.Year?, known: YearCover?) -> YearCover? {
        let previews = YearPreviews(year: name)
        let changed = (try? FileManager.default.attributesOfItem(atPath: previews.metaFile.path))?[.modificationDate] as? Date
        if let known, known.changed == changed { return nil }
        let aspects = previews.aspects()
        let id = year.map { YearCatalog.cover(of: $0, previews: aspects) } ?? YearCatalog.cover([], previews: aspects)
        return YearCover(image: id.flatMap { previews.thumbnail($0, edge: YearPreviews.smallEdge) }, count: aspects.count, changed: changed)
    }
}
