import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import RAWViewer

/// Synthetic files: a JPEG written by ImageIO, and the same EXIF wrapped as RAF, DNG and CR3.
final class CameraHeaderTests: XCTestCase {
    private var directory: URL!
    private static let date = "2026:05:23 10:38:44"

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("header-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func write(_ data: Data, _ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    /// Left half red, right half blue, so a rotation shows.
    private func picture(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return context.makeImage()!
    }

    private func jpegData(width: Int = 1200, height: Int = 800, orientation: Int = 1, thumbnail: Bool = true) -> Data {
        let data = NSMutableData()
        let sink = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(sink, picture(width: width, height: height), [
            kCGImagePropertyOrientation: orientation,
            kCGImageDestinationEmbedThumbnail: thumbnail,
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: Self.date,
                kCGImagePropertyExifExposureTime: 0.004,
                kCGImagePropertyExifExposureBiasValue: -0.7,
            ],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(sink))
        return data as Data
    }

    /// The first pixel's red and blue, from the top left corner region.
    private func corner(_ image: CGImage) -> (red: UInt8, blue: UInt8) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image.cropping(to: CGRect(x: 4, y: 4, width: 1, height: 1))!,
                     in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (pixel[0], pixel[2])
    }

    /// A little-endian TIFF directory with inline or appended values.
    private func tiff(_ tags: [(tag: Int, type: Int, count: Int, value: Data)]) -> Data {
        func le(_ value: Int, _ size: Int) -> Data { Data((0..<size).map { UInt8(value >> ($0 * 8) & 0xFF) }) }
        var directory = Data("II".utf8) + le(42, 2) + le(8, 4) + le(tags.count, 2)
        var extra = Data()
        let extraStart = 8 + 2 + tags.count * 12 + 4
        for tag in tags {
            directory += le(tag.tag, 2) + le(tag.type, 2) + le(tag.count, 4)
            if tag.value.count <= 4 {
                directory += tag.value + Data(count: 4 - tag.value.count)
            } else {
                directory += le(extraStart + extra.count, 4)
                extra += tag.value
            }
        }
        return directory + le(0, 4) + extra
    }

    private func long(_ value: Int) -> Data { Data((0..<4).map { UInt8(value >> ($0 * 8) & 0xFF) }) }

    func testJPEG() throws {
        let url = try write(jpegData(), "a.jpg")
        let header = try XCTUnwrap(CameraHeader.read(url))
        XCTAssertEqual(header.dateText, Self.date)
        XCTAssertEqual(header.exposure?.time ?? 0, 0.004, accuracy: 1e-6)
        XCTAssertEqual(header.exposure?.bias ?? 0, -0.7, accuracy: 1e-3)
        let image = try XCTUnwrap(header.thumbnailImage())
        XCTAssertEqual(max(image.width, image.height), 160)
        XCTAssertEqual(Double(image.width) / Double(image.height), 1.5, accuracy: 0.03)
    }

    func testMatchesImageIO() throws {
        let url = try write(jpegData(), "a.jpg")
        let (date, exposure) = FolderScanner.exifInfo(url)
        let reference = FolderScanner.imageIOInfo(url)
        XCTAssertEqual(date, reference.date)
        XCTAssertEqual(exposure?.time ?? 0, reference.exposure?.time ?? 1, accuracy: 1e-9)
        XCTAssertEqual(exposure?.bias ?? 0, reference.exposure?.bias ?? 1, accuracy: 1e-9)
    }

    /// The thumbnail turns the same way ImageIO turns the photo.
    func testThumbnailIsUpright() throws {
        for orientation in [1, 3, 6, 8] {
            let url = try write(jpegData(orientation: orientation), "o\(orientation).jpg")
            let image = try XCTUnwrap(CameraHeader.read(url)?.thumbnailImage())
            let reference = try XCTUnwrap(PreviewDecoder().thumbnail(url: url, kind: .jpeg, maxPixelSize: 160))
            XCTAssertEqual(image.width > image.height, reference.width > reference.height, "orientation \(orientation)")
            XCTAssertEqual(corner(image).red > 128, corner(reference).red > 128, "orientation \(orientation)")
            XCTAssertEqual(corner(image).blue > 128, corner(reference).blue > 128, "orientation \(orientation)")
        }
    }

    func testRAFReadsTheEmbeddedJPEG() throws {
        var raf = Data("FUJIFILMCCD-RAW ".utf8) + Data(count: 68)
        raf += Data([0, 0, 0, 148, 0, 0, 0, 0]) + Data(count: 56)
        let url = try write(raf + jpegData(), "a.raf")
        let header = try XCTUnwrap(CameraHeader.read(url))
        XCTAssertEqual(header.dateText, Self.date)
        XCTAssertNotNil(header.thumbnailImage())
    }

    func testDNGThumbnailStrip() throws {
        let strip = jpegData(width: 160, height: 120, thumbnail: false)
        func file(_ offset: Int) -> Data {
            tiff([(0x100, 4, 1, long(160)), (0x101, 4, 1, long(120)), (0x103, 3, 1, long(7)),
                  (0x111, 4, 1, long(offset)), (0x117, 4, 1, long(strip.count)),
                  (0x132, 2, 20, Data(Self.date.utf8) + Data([0]))])
        }
        let url = try write(file(file(0).count) + strip, "a.dng")
        let header = try XCTUnwrap(CameraHeader.read(url))
        XCTAssertEqual(header.dateText, Self.date)
        XCTAssertEqual(header.thumbnailImage()?.width, 160)
    }

    func testCR3Boxes() throws {
        func box(_ type: String, _ body: Data) -> Data {
            let size = body.count + 8
            return Data([UInt8(size >> 24 & 0xFF), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)])
                + Data(type.utf8) + body
        }
        let uuid = Data([0x85, 0xC0, 0xB6, 0x87, 0x82, 0x0F, 0x11, 0xE0, 0x81, 0x11, 0xF4, 0xCE, 0x46, 0x2B, 0x6A, 0x48])
        let thumb = jpegData(width: 160, height: 120, thumbnail: false)
        let canon = box("uuid", uuid
            + box("CMT1", tiff([(0x112, 3, 1, long(8))]))
            + box("CMT2", tiff([(0x9003, 2, 20, Data(Self.date.utf8) + Data([0])),
                                (0xA002, 4, 1, long(6000)), (0xA003, 4, 1, long(4000))]))
            + box("THMB", Data(count: 16) + thumb))
        let url = try write(box("ftyp", Data("crx ".utf8) + Data(count: 8)) + box("moov", canon), "a.cr3")
        let header = try XCTUnwrap(CameraHeader.read(url))
        XCTAssertEqual(header.dateText, Self.date)
        XCTAssertEqual(header.orientation, 8)
        let image = try XCTUnwrap(header.thumbnailImage())
        XCTAssertEqual(Double(image.height) / Double(image.width), 1.5, accuracy: 0.05, "bars cut off, turned upright")
    }

    func testBarsAreCutOff() {
        XCTAssertEqual(CameraHeader.contentRect(width: 160, height: 120, pixelWidth: 6000, pixelHeight: 4000),
                       CGRect(x: 0, y: 8, width: 160, height: 104))
        XCTAssertNil(CameraHeader.contentRect(width: 160, height: 120, pixelWidth: 4000, pixelHeight: 3000))
        XCTAssertNil(CameraHeader.contentRect(width: 160, height: 120, pixelWidth: nil, pixelHeight: nil))
    }

    /// Broken input is "ask ImageIO", never a crash.
    func testGarbageAndTruncatedFiles() throws {
        XCTAssertNil(CameraHeader.read(directory.appendingPathComponent("missing.jpg")))
        XCTAssertNil(CameraHeader.read(try write(Data("x".utf8), "tiny.raf")))
        XCTAssertNil(CameraHeader.read(try write(Data(repeating: 0xFF, count: 5000), "ff.arw")))
        let jpeg = jpegData()
        for length in stride(from: 12, to: 2000, by: 7) {
            _ = CameraHeader.read(try write(jpeg.prefix(length), "cut.jpg"))?.thumbnailImage()
        }
        var state: UInt64 = 42
        for _ in 0..<300 {
            var bytes = jpeg.prefix(4000)
            for _ in 0..<20 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                bytes[Int(state >> 33) % bytes.count] = UInt8(truncatingIfNeeded: state >> 20)
            }
            _ = CameraHeader.read(try write(bytes, "noise.jpg"))?.thumbnailImage()
        }
    }
}
