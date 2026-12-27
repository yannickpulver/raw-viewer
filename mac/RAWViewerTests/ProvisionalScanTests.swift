import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import RAWViewer

/// A slow scan opens the folder in file-date order and re-sorts once the capture dates are in.
@MainActor
final class ProvisionalScanTests: XCTestCase {
    private var root: URL!
    /// The app's own files, outside the scanned folder.
    private var support: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var library: Library!
    private var viewedStore: ViewedStore!
    private let gate = AsyncSemaphore(value: 0)
    private let count = 30

    override func setUp() async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("provisional-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        support = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("provisional-support-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        suiteName = "RAWViewerTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: Preferences.Keys.didImportLegacyCache)
        viewedStore = ViewedStore(directory: support.appendingPathComponent("viewed", isDirectory: true))

        var scanner = FolderScanner(provisionalDelay: 0)
        let gate = self.gate
        scanner.afterProvisional = { await gate.wait() }
        library = Library(preferences: Preferences(defaults: defaults),
                          recents: RecentFolders(defaults: defaults),
                          summaryStore: FolderSummaryStore(file: support.appendingPathComponent("summaries.json")),
                          picks: FolderPicks(directory: support.appendingPathComponent("picks", isDirectory: true)),
                          viewedStore: viewedStore,
                          lightroomMarks: LightroomMarks(file: support.appendingPathComponent("marks.tsv")),
                          scanner: scanner)

        // The capture order (00 first) runs against the file dates (29 first).
        for index in 0..<count { try writeJPEG(index) }
    }

    override func tearDown() async throws {
        await gate.signal()
        library.closeFolder()
        library = nil
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: support)
    }

    private func writeJPEG(_ index: Int) throws {
        let url = root.appendingPathComponent(String(format: "IMG_%02d.jpg", index))
        let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let sink = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(sink, context.makeImage()!, [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: String(format: "2026:05:23 10:%02d:00", index)
            ]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(sink))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000_000 - Double(index))], ofItemAtPath: url.path)
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("timed out: \(what)")
    }

    private func openProvisionally() async throws {
        library.openFolder(root)
        try await wait("provisional") { library.isReadingDates }
        XCTAssertEqual(library.files.count, count)
        XCTAssertTrue(library.hasLoadedFolder)
        XCTAssertNotEqual(library.files.map(\.name), captureOrder, "still in file-date order")
    }

    private func finish() async throws {
        await gate.signal()
        try await wait("final") { !library.isScanning }
        XCTAssertFalse(library.isReadingDates)
        XCTAssertNil(library.scanProgressText)
        XCTAssertEqual(library.files.map(\.name), captureOrder)
    }

    private var captureOrder: [String] { (0..<count).map { String(format: "IMG_%02d.jpg", $0) } }

    func testAnUntouchedFolderEndsUpOnItsFirstPhoto() async throws {
        try await openProvisionally()
        try await finish()
        XCTAssertEqual(library.index, 0)
        XCTAssertEqual(library.selectedFiles.map(\.name), ["IMG_00.jpg"])
    }

    func testThePhotoOnScreenStaysAfterNavigating() async throws {
        try await openProvisionally()
        library.navigate(by: 3)
        let current = try XCTUnwrap(library.currentFile)
        library.setRating(4, for: current)
        try await finish()
        XCTAssertEqual(library.currentFile, current)
        XCTAssertEqual(library.rating(for: current.url), 4)
        await library.flushPendingWrites()
    }

    func testAResumedPhotoStays() async throws {
        let key = ViewedStore.key(root.appendingPathComponent("IMG_17.jpg"))
        viewedStore.save(ViewedStore.Entry(viewed: [], last: key, mode: .jpeg), folder: root)
        try await openProvisionally()
        XCTAssertEqual(library.currentFile?.name, "IMG_17.jpg")
        try await finish()
        XCTAssertEqual(library.currentFile?.name, "IMG_17.jpg")
    }

    /// A mark is stored under the capture time, so it has to wait for it.
    func testLightroomMarksWaitForTheDates() async throws {
        try await openProvisionally()
        library.toggleLightroomMark()
        XCTAssertTrue(library.lightroomMarked.isEmpty)
        try await finish()
        library.toggleLightroomMark()
        XCTAssertEqual(library.lightroomMarked.count, 1)
    }

    /// Opening an empty folder changes nothing, but it did stop the running scan.
    func testAnEmptyFolderDoesNotLeaveTheOldOneProvisional() async throws {
        try await openProvisionally()
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        library.openFolder(empty)
        await gate.signal()
        await gate.signal()
        try await wait("final") { !library.isScanning && library.folder == root }
        XCTAssertFalse(library.isReadingDates)
        XCTAssertEqual(library.files.map(\.name), captureOrder)
    }

    func testClosingWhileDatesAreReadStaysClosed() async throws {
        try await openProvisionally()
        library.closeFolder()
        await gate.signal()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(library.hasLoadedFolder)
        XCTAssertFalse(library.isReadingDates)
        XCTAssertNil(library.folder)
    }
}
