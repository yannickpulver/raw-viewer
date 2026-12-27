import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// The few EXIF values the scanner needs and the camera's own ~160 px thumbnail, read from the
/// first kilobytes of a file instead of through ImageIO, which opens the whole image. Knows JPEG,
/// RAF, CR3 and plain TIFF containers (DNG, ARW, CR2, NEF, …). `nil` or a missing value means
/// "ask ImageIO", never "the file has none".
struct CameraHeader {
    /// EXIF `yyyy:MM:dd HH:mm:ss`: `DateTimeOriginal`, else `DateTimeDigitized`, else `DateTime`.
    var dateText: String? { dateTimeOriginal ?? dateTimeDigitized ?? dateTime }
    private(set) var exposure: Exposure?
    /// EXIF orientation, 1...8. The thumbnail is stored unrotated.
    private(set) var orientation = 1
    /// The thumbnail's JPEG bytes.
    private(set) var thumbnail: Data?

    private var dateTimeOriginal: String?
    private var dateTimeDigitized: String?
    private var dateTime: String?
    private var pixelWidth: Int?
    private var pixelHeight: Int?

    static func read(_ url: URL) -> CameraHeader? {
        guard let source = HeaderSource(url: url), let magic = source.bytes(0, 12) else { return nil }
        var header = CameraHeader()
        let found: Bool
        if magic.starts(with: [0xFF, 0xD8]) {
            found = header.parseJPEG(source, at: 0)
        } else if magic.starts(with: Array("FUJIFILM".utf8)) {
            // Spec 03 §5: the embedded JPEG's offset sits at byte 84.
            guard let offset = source.uint(84, 4) else { return nil }
            found = header.parseJPEG(source, at: offset)
        } else if Array(magic[4..<8]) == Array("ftyp".utf8) {
            found = header.parseCR3(source)
        } else {
            found = header.parseTIFF(source, at: 0)
        }
        return found ? header : nil
    }

    // MARK: - Containers

    /// Walks the JPEG segments up to the EXIF one.
    private mutating func parseJPEG(_ source: HeaderSource, at start: Int) -> Bool {
        guard source.uint(start, 2) == 0xFFD8 else { return false }
        var offset = start + 2
        for _ in 0..<32 {
            guard let marker = source.uint(offset, 2), marker >> 8 == 0xFF, marker != 0xFFDA,
                  let length = source.uint(offset + 2, 2), length >= 2 else { return false }
            if marker == 0xFFE1, source.bytes(offset + 4, 6) == Array("Exif".utf8) + [0, 0] {
                return parseTIFF(source, at: offset + 10)
            }
            offset += 2 + length
        }
        return false
    }

    private static let canonUUID: [UInt8] = [0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0,
                                             0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48]

    /// CR3 is an ISO media file: `moov` → Canon's `uuid` box → `CMT1` (IFD0), `CMT2` (the EXIF
    /// IFD), `THMB` (the thumbnail).
    private mutating func parseCR3(_ source: HeaderSource) -> Bool {
        guard let moov = source.boxes(from: 0, to: .max).first(where: { $0.type == "moov" }),
              let canon = source.boxes(from: moov.start, to: moov.end).first(where: {
                  $0.type == "uuid" && source.bytes($0.start, 16) == Self.canonUUID
              }) else { return false }
        var found = false
        for box in source.boxes(from: canon.start + 16, to: canon.end) {
            switch box.type {
            case "CMT1":
                found = parseTIFF(source, at: box.start) || found
            case "CMT2":
                if let tiff = TIFF(source: source, base: box.start) { readExif(tiff.firstIFD.entries) }
            case "THMB":
                // Version, size and length fields of 12 to 16 bytes, depending on the version.
                guard let body = source.bytes(box.start, box.end - box.start),
                      let soi = (8..<max(8, min(24, body.count - 2))).first(where: {
                          body[$0] == 0xFF && body[$0 + 1] == 0xD8
                      }) else { continue }
                thumbnail = Data(body[soi...])
            default:
                break
            }
        }
        return found
    }

    private mutating func parseTIFF(_ source: HeaderSource, at base: Int) -> Bool {
        guard let tiff = TIFF(source: source, base: base) else { return false }
        let main = tiff.firstIFD
        orientation = main.entries[0x0112]?.int ?? 1
        dateTime = main.entries[0x0132]?.text
        if let exif = main.entries[0x8769]?.int { readExif(tiff.ifd(at: exif).entries) }

        let second = main.next > 0 ? tiff.ifd(at: main.next).entries : [:]
        if let offset = second[0x0201]?.int, let length = second[0x0202]?.int {
            thumbnail = tiff.jpeg(at: offset, length: length)
        } else if let compression = main.entries[0x0103]?.int, compression == 6 || compression == 7,
                  let width = main.entries[0x0100]?.int, width <= 512,
                  let offset = main.entries[0x0111]?.int, let length = main.entries[0x0117]?.int {
            // DNG: the first IFD is the thumbnail itself, one JPEG strip.
            thumbnail = tiff.jpeg(at: offset, length: length)
        }
        return true
    }

    private mutating func readExif(_ entries: [Int: TIFF.Entry]) {
        dateTimeOriginal = entries[0x9003]?.text
        dateTimeDigitized = entries[0x9004]?.text
        if let time = entries[0x829A]?.rational, time > 0 {
            exposure = Exposure(time: time, bias: entries[0x9204]?.rational ?? 0)
        }
        pixelWidth = entries[0xA002]?.int
        pixelHeight = entries[0xA003]?.int
    }

    // MARK: - Thumbnail

    /// The upright thumbnail without the black bars cameras add to fit every aspect ratio into
    /// 160x120. `nil` when the file has none that is worth showing.
    func thumbnailImage() -> CGImage? {
        guard let thumbnail,
              let source = CGImageSourceCreateWithData(thumbnail as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              max(image.width, image.height) >= 100,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        let crop = Self.contentRect(width: image.width, height: image.height,
                                    pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        guard let content = crop.map(image.cropping(to:)) ?? image,
              let turn = Self.rotation(orientation) else { return nil }

        // Nothing on screen needs more than 160 px, and one of these is kept for every file.
        // The photo's exact shape, so nothing moves when the preview replaces the placeholder.
        let edge = min(160, CGFloat(max(content.width, content.height)))
        var aspect = CGFloat(content.width) / CGFloat(content.height)
        if crop != nil, let pixelWidth, let pixelHeight { aspect = CGFloat(pixelWidth) / CGFloat(pixelHeight) }
        let width = max(1, (aspect >= 1 ? edge : edge * aspect).rounded())
        let height = max(1, (aspect >= 1 ? edge / aspect : edge).rounded())
        let sideways = orientation == 6 || orientation == 8
        let size = sideways ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        context.translateBy(x: size.width / 2, y: size.height / 2)
        context.rotate(by: turn)
        context.draw(content, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
        return context.makeImage()
    }

    /// The part of the thumbnail that has the photo's aspect ratio. `nil` when there are no bars.
    /// One pixel tighter than the ratio asks for: Fujifilm's bars are 8 px where 6.7 would do.
    static func contentRect(width: Int, height: Int, pixelWidth: Int?, pixelHeight: Int?) -> CGRect? {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else { return nil }
        let aspect = Double(pixelWidth) / Double(pixelHeight)
        let w = Double(width), h = Double(height)
        let barY = ((h - w / aspect) / 2).rounded(.up) + 1, barX = ((w - h * aspect) / 2).rounded(.up) + 1
        if barY >= 3, h > 2 * barY { return CGRect(x: 0, y: barY, width: w, height: h - 2 * barY) }
        if barX >= 3, w > 2 * barX { return CGRect(x: barX, y: 0, width: w - 2 * barX, height: h) }
        return nil
    }

    /// Counter-clockwise radians. Mirrored orientations, which no camera writes, are left to ImageIO.
    private static func rotation(_ orientation: Int) -> CGFloat? {
        switch orientation {
        case 1: return 0
        case 3: return .pi
        case 6: return -.pi / 2
        case 8: return .pi / 2
        default: return nil
        }
    }
}

// MARK: - TIFF

private struct TIFF {
    struct Entry {
        let type: Int
        let count: Int
        let bytes: [UInt8]
        let littleEndian: Bool

        private func uint(_ offset: Int, _ size: Int) -> Int? {
            guard offset + size <= bytes.count else { return nil }
            let slice = bytes[offset..<offset + size]
            return (littleEndian ? Array(slice.reversed()) : Array(slice)).reduce(0) { $0 << 8 | Int($1) }
        }

        /// A single SHORT or LONG. `nil` for lists, such as the strips of an uncompressed image.
        var int: Int? {
            guard count == 1 else { return nil }
            return type == 3 ? uint(0, 2) : (type == 4 || type == 13 ? uint(0, 4) : nil)
        }

        var text: String? {
            guard type == 2 else { return nil }
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }

        /// RATIONAL or SRATIONAL.
        var rational: Double? {
            guard type == 5 || type == 10, let top = uint(0, 4), let bottom = uint(4, 4), bottom != 0 else { return nil }
            guard type == 10 else { return Double(top) / Double(bottom) }
            return Double(Int32(truncatingIfNeeded: top)) / Double(Int32(truncatingIfNeeded: bottom))
        }
    }

    private static let typeSizes = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 9: 4, 10: 8, 13: 4]

    let source: HeaderSource
    let base: Int
    let littleEndian: Bool
    private(set) var firstIFD: (entries: [Int: Entry], next: Int) = ([:], 0)

    init?(source: HeaderSource, base: Int) {
        guard let order = source.bytes(base, 2), order == [0x49, 0x49] || order == [0x4D, 0x4D] else { return nil }
        self.source = source
        self.base = base
        littleEndian = order[0] == 0x49
        guard uint(2, 2) == 42, let first = uint(4, 4) else { return nil }
        firstIFD = ifd(at: first)
        guard !firstIFD.entries.isEmpty else { return nil }
    }

    private func uint(_ offset: Int, _ size: Int) -> Int? {
        source.uint(base + offset, size, littleEndian: littleEndian)
    }

    /// The tags of one directory; values longer than 64 bytes (maker notes) are skipped.
    func ifd(at offset: Int) -> (entries: [Int: Entry], next: Int) {
        guard offset > 0, let count = uint(offset, 2), count <= 512 else { return ([:], 0) }
        var entries: [Int: Entry] = [:]
        for index in 0..<count {
            let start = offset + 2 + index * 12
            guard let tag = uint(start, 2), let type = uint(start + 2, 2), let n = uint(start + 4, 4) else { break }
            guard let size = Self.typeSizes[type], n > 0, n <= 64 else { continue }
            let length = size * n
            guard let position = length <= 4 ? start + 8 : uint(start + 8, 4),
                  let bytes = source.bytes(base + position, length) else { continue }
            entries[tag] = Entry(type: type, count: n, bytes: bytes, littleEndian: littleEndian)
        }
        return (entries, uint(offset + 2 + count * 12, 4) ?? 0)
    }

    func jpeg(at offset: Int, length: Int) -> Data? {
        guard length <= 512_000, let bytes = source.bytes(base + offset, length),
              bytes.starts(with: [0xFF, 0xD8]) else { return nil }
        return Data(bytes)
    }
}

// MARK: - File access

/// Random access to a file through one 64 KB window, which covers all of a camera's header in a
/// single read; that is what counts on a network drive.
private final class HeaderSource {
    private static let windowSize = 65_536
    private let descriptor: Int32
    private var window: [UInt8] = []
    private var windowStart = 0

    init?(url: URL) {
        descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return nil }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    func bytes(_ offset: Int, _ count: Int) -> [UInt8]? {
        guard offset >= 0, count >= 0, count <= 1_000_000, offset <= Int.max - count else { return nil }
        if offset < windowStart || offset + count > windowStart + window.count {
            window = [UInt8](unsafeUninitializedCapacity: max(Self.windowSize, count)) { buffer, filled in
                filled = max(0, pread(descriptor, buffer.baseAddress, buffer.count, off_t(offset)))
            }
            windowStart = offset
        }
        guard count <= window.count - (offset - windowStart) else { return nil }
        let start = offset - windowStart
        return Array(window[start..<start + count])
    }

    func uint(_ offset: Int, _ size: Int, littleEndian: Bool = false) -> Int? {
        guard let bytes = bytes(offset, size) else { return nil }
        return (littleEndian ? bytes.reversed() : bytes).reduce(0) { $0 << 8 | Int($1) }
    }

    /// The ISO media boxes between two offsets; `start` is where a box's content begins.
    func boxes(from: Int, to: Int) -> [(type: String, start: Int, end: Int)] {
        var result: [(type: String, start: Int, end: Int)] = []
        var offset = from
        while result.count < 64, offset < to, let size = uint(offset, 4), size >= 8,
              let name = bytes(offset + 4, 4) {
            result.append((String(decoding: name, as: UTF8.self), offset + 8, offset + size))
            offset += size
        }
        return result
    }
}
