import CoreGraphics
import Foundation
import ImageIO

/// Lightroom's own previews of a catalog (`<catalog> Previews.lrdata`), read only. They show the
/// edit, and they are there even when the drive with the originals is not. Lightroom may have
/// deleted some or all of them.
final class LightroomPreviews: @unchecked Sendable {
    struct Entry: Equatable, Sendable {
        var uuid: String
        /// Changes with every edit.
        var digest: String
        /// Stored unrotated: `AB` upright, `DA` / `BC` a quarter turn, `CD` upside down, `BA` mirrored.
        var orientation: String
    }

    let entries: [Int: Entry]
    private let folder: URL
    private let copies: URL
    private let pixels: LightroomCatalog.Database?
    private let lock = NSLock()

    static func folder(for catalog: URL) -> URL {
        catalog.deletingLastPathComponent().appendingPathComponent("\(LightroomCatalog.name(catalog)) Previews.lrdata", isDirectory: true)
    }

    /// Without previews there are simply no entries.
    init(catalog: URL) {
        folder = Self.folder(for: catalog)
        copies = YearCatalog.copies.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var entries: [Int: Entry] = [:]
        if let db = try? YearCatalog.openCopy(of: folder.appendingPathComponent("previews.db"), in: copies) {
            for row in (try? db.query("SELECT imageId, uuid, digest, orientation FROM ImageCacheEntry")) ?? [] {
                guard let id = YearCatalog.int(row[0]), let uuid = row[1] as? String, let digest = row[2] as? String,
                      uuid.count > 4 else { continue }
                entries[id] = Entry(uuid: uuid, digest: digest, orientation: row[3] as? String ?? "AB")
            }
            db.close()
        }
        self.entries = entries
        pixels = entries.isEmpty ? nil : try? YearCatalog.openCopy(of: folder.appendingPathComponent("root-pixels.db"), in: copies)
    }

    deinit {
        pixels?.close()
        try? FileManager.default.removeItem(at: copies)
    }

    /// The smallest stored size of at least `edge` pixels, else the largest there is, upright and
    /// at most `edge` pixels.
    func image(_ entry: Entry, edge: Int) -> CGImage? {
        let subfolder = folder.appendingPathComponent("\(entry.uuid.prefix(1))/\(entry.uuid.prefix(4))", isDirectory: true)
        let start = "\(entry.uuid)-\(entry.digest)_"
        let sizes = ((try? FileManager.default.contentsOfDirectory(atPath: subfolder.path)) ?? [])
            .filter { $0.hasPrefix(start) }
            .compactMap { Int($0.dropFirst(start.count)) }
        let enough = Double(edge) * 0.9
        let order = sizes.filter { Double($0) >= enough }.sorted() + sizes.filter { Double($0) < enough }.sorted(by: >)
        for size in order {
            let file = subfolder.appendingPathComponent("\(start)\(size)")
            if let source = CGImageSourceCreateWithURL(file as CFURL, nil),
               let image = Self.upright(source, entry.orientation, edge: edge) { return image }
        }
        lock.lock()
        let data = try? pixels?.query("SELECT jpegData FROM RootPixels WHERE uuid = ? AND digest = ?", [entry.uuid, entry.digest]).first?.first as? Data
        lock.unlock()
        guard let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return Self.upright(source, entry.orientation, edge: edge)
    }

    private static func upright(_ source: CGImageSource, _ orientation: String, edge: Int) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: edge,
                                        kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return turn(image, orientation)
    }

    static func turn(_ image: CGImage, _ orientation: String) -> CGImage? {
        guard ["DA", "BC", "CD", "BA"].contains(orientation) else { return image }
        let quarter = orientation == "DA" || orientation == "BC"
        let width = quarter ? image.height : image.width, height = quarter ? image.width : image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.translateBy(x: Double(width) / 2, y: Double(height) / 2)
        switch orientation {
        case "DA": context.rotate(by: .pi / 2)
        case "BC": context.rotate(by: -.pi / 2)
        case "CD": context.rotate(by: .pi)
        default: context.scaleBy(x: -1, y: 1)
        }
        context.draw(image, in: CGRect(x: -Double(image.width) / 2, y: -Double(image.height) / 2,
                                       width: Double(image.width), height: Double(image.height)))
        return context.makeImage()
    }
}
