import XCTest
@testable import RAWViewer

final class LightroomMarksTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lr-marks-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func file(_ name: String, at time: String, in folder: String = "/shoot") -> MediaFile {
        MediaFile(url: URL(fileURLWithPath: "\(folder)/\(name)"), kind: .raw,
                  captureDate: LightroomMarks.timeFormatter.date(from: time)!, subfolder: "")
    }

    func testMarksRoundTripThroughTheMarksFile() throws {
        let marks = LightroomMarks(file: dir.appendingPathComponent("lightroom-marks.tsv"))
        let a = file("DSCF8432.RAF", at: "2026-06-14T18:56:10")
        let b = file("XT5Y5107.RAF", at: "2026-05-25T22:13:04")
        XCTAssertTrue(marks.set([a, b], marked: true))

        let text = try String(contentsOf: marks.file, encoding: .utf8)
        let lines = text.split(separator: "\n").filter { !$0.hasPrefix("#") }
        XCTAssertEqual(lines, ["XT5Y5107.RAF\t2026-05-25T22:13:04\t/shoot/XT5Y5107.RAF",
                               "DSCF8432.RAF\t2026-06-14T18:56:10\t/shoot/DSCF8432.RAF"])

        let reread = LightroomMarks(file: marks.file)
        XCTAssertTrue(reread.contains(a))
        XCTAssertEqual(reread.all.map(\.key), ["XT5Y5107.RAF@2026-05-25T22:13:04", "DSCF8432.RAF@2026-06-14T18:56:10"])

        XCTAssertTrue(reread.set([b], marked: false))
        XCTAssertEqual(LightroomMarks(file: marks.file).all.map(\.name), ["DSCF8432.RAF"])
    }

    /// The shoot moved from the Desktop to the SSD: same name and capture time, new path.
    func testAMarkFollowsThePhotoToAnotherFolder() {
        let marks = LightroomMarks(file: dir.appendingPathComponent("lightroom-marks.tsv"))
        marks.set([file("DSCF0001.RAF", at: "2026-09-05T10:00:00", in: "/Users/me/Desktop/shoot")], marked: true)
        let moved = file("DSCF0001.RAF", at: "2026-09-05T10:00:00", in: "/Volumes/SSD/shoot")
        let otherShoot = file("DSCF0001.RAF", at: "2026-10-01T09:00:00", in: "/Volumes/SSD/other")
        XCTAssertEqual(marks.marked(in: [moved, otherShoot]), [moved.url])
    }

    func testMissingOrForeignLinesAreIgnored() throws {
        let url = dir.appendingPathComponent("lightroom-marks.tsv")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "# header\n\nonly-a-name\nA.RAF\t2026-01-01T00:00:00\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(LightroomMarks(file: url).all.map(\.key), ["A.RAF@2026-01-01T00:00:00"])
        XCTAssertTrue(LightroomMarks(file: dir.appendingPathComponent("missing.tsv")).all.isEmpty)
    }
}

@MainActor
final class LibraryLightroomMarkTests: XCTestCase {
    private var root: URL!
    private var suiteName: String!
    private var marks: LightroomMarks!
    private var library: Library!

    override func setUp() async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lr-library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suiteName = "RAWViewerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: Preferences.Keys.didImportLegacyCache)
        marks = LightroomMarks(file: root.appendingPathComponent("support/lightroom-marks.tsv"))
        library = Library(preferences: Preferences(defaults: defaults),
                          recents: RecentFolders(defaults: defaults),
                          summaryStore: FolderSummaryStore(file: root.appendingPathComponent("support/summaries.json")),
                          viewedStore: ViewedStore(directory: root.appendingPathComponent("support/viewed")),
                          lightroomMarks: marks)
    }

    override func tearDown() async throws {
        library = nil
        UserDefaults().removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    private func openShoot(_ count: Int) async throws -> URL {
        let shoot = root.appendingPathComponent("shoot", isDirectory: true)
        try FileManager.default.createDirectory(at: shoot, withIntermediateDirectories: true)
        for index in 0..<count {
            FileManager.default.createFile(atPath: shoot.appendingPathComponent("IMG_000\(index).cr3").path,
                                           contents: Data("x".utf8))
        }
        library.openFolder(shoot)
        for _ in 0..<600 where library.isScanning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(library.files.count, count)
        return shoot
    }

    func testPMarksAndUnmarksTheCurrentPhotoWithoutMoving() async throws {
        _ = try await openShoot(3)
        let current = try XCTUnwrap(library.currentFile)
        let revision = library.ratingsRevision

        library.toggleLightroomMark()
        XCTAssertTrue(library.isMarkedForLightroom(current.url))
        XCTAssertEqual(library.currentFile, current)
        XCTAssertGreaterThan(library.ratingsRevision, revision)
        XCTAssertTrue(marks.contains(current))
        XCTAssertEqual(library.rating(for: current.url), 0, "a mark is not a rating")

        library.toggleLightroomMark()
        XCTAssertFalse(library.isMarkedForLightroom(current.url))
        XCTAssertFalse(marks.contains(current))
    }

    func testMarksAreShownAgainWhenTheFolderIsReopened() async throws {
        let shoot = try await openShoot(2)
        let second = library.files[1]
        library.select(index: 1)
        library.toggleLightroomMark()

        library.closeFolder()
        XCTAssertTrue(library.lightroomMarked.isEmpty)
        library.openFolder(shoot)
        for _ in 0..<600 where library.isScanning { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(library.lightroomMarked, [second.url])
    }
}
