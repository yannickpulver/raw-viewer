import SQLite3
import XCTest
@testable import RAWViewer

/// Against a small catalog with the Lightroom Classic 15 columns the sync touches, in WAL
/// mode like the real one.
final class LightroomCatalogTests: XCTestCase {
    private var dir: URL!
    private var catalog: URL!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lrcat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        catalog = dir.appendingPathComponent("catalog-2026.lrcat")
        try Self.makeCatalog(catalog, files: [(11, "DSCF8432.RAF", 1), (12, "XT5Y5107.RAF", 1), (13, "XT5Y5107.RAF", 2)], images: """
            (21, '2026-06-14T18:56:10.450', NULL, 11),
            (22, '2026-03-07T23:05:56', NULL, 12),
            (23, '2026-05-25T22:13:04', NULL, 13),
            (24, '2026-05-25T22:13:04', 23, 13)
            """)
    }

    /// A catalog with the Lightroom Classic 15 columns the sync touches. `files`: id, file name,
    /// folder; `images`: SQL value rows (id, captureTime, masterImage, rootFile).
    static func makeCatalog(_ url: URL, files: [(Int, String, Int)], images: String) throws {
        let fileRows = files.map { id, name, folder -> String in
            let dot = name.lastIndex(of: ".")!
            return "(\(id), '\(name[..<dot])', '\(name[name.index(after: dot)...])', '\(name.lowercased())', \(folder))"
        }.joined(separator: ", ")
        try sql(url, """
            PRAGMA journal_mode = WAL;
            CREATE TABLE Adobe_variablesTable (id_local INTEGER PRIMARY KEY, id_global UNIQUE NOT NULL, name, type, value NOT NULL DEFAULT '');
            CREATE TABLE AgLibraryFile (id_local INTEGER PRIMARY KEY, baseName NOT NULL DEFAULT '', extension NOT NULL DEFAULT '', lc_idx_filename NOT NULL DEFAULT '', folder INTEGER NOT NULL DEFAULT 0);
            CREATE UNIQUE INDEX index_AgLibraryFile_nameAndFolder ON AgLibraryFile (lc_idx_filename, folder);
            CREATE TABLE Adobe_images (id_local INTEGER PRIMARY KEY, captureTime, masterImage INTEGER, rootFile INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE AgLibraryCollection (id_local INTEGER PRIMARY KEY, creationId NOT NULL DEFAULT '', genealogy NOT NULL DEFAULT '', imageCount, name NOT NULL DEFAULT '', parent INTEGER, systemOnly NOT NULL DEFAULT '');
            CREATE TABLE AgLibraryCollectionContent (id_local INTEGER PRIMARY KEY, collection INTEGER NOT NULL DEFAULT 0, content, owningModule);
            CREATE TABLE AgLibraryCollectionChangeCounter (collection PRIMARY KEY, changeCounter DEFAULT 0, lastSyncedChangeCounter DEFAULT 0);
            CREATE TABLE AgLibraryCollectionImage (id_local INTEGER PRIMARY KEY, collection INTEGER NOT NULL DEFAULT 0, image INTEGER NOT NULL DEFAULT 0, pick NOT NULL DEFAULT 0, positionInCollection);
            CREATE TABLE AgLibraryCollectionImageChangeCounter (collectionImage PRIMARY KEY, collection NOT NULL, image NOT NULL, changeCounter DEFAULT 0, lastSyncedChangeCounter DEFAULT 0);
            INSERT INTO Adobe_variablesTable VALUES (1, 'A', 'Adobe_entityIDCounter', NULL, 1000.0);
            INSERT INTO AgLibraryCollectionChangeCounter VALUES (7, 500, 0);
            INSERT INTO AgLibraryFile VALUES \(fileRows);
            INSERT INTO Adobe_images VALUES \(images);
            """)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func sql(_ text: String) throws { try Self.sql(catalog, text) }

    static func sql(_ url: URL, _ text: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var persist: Int32 = 0
        sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persist)
        guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else {
            throw LightroomCatalog.Failure.sqlite(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func rows(_ text: String) throws -> [[String]] { try Self.rows(catalog, text) }

    static func rows(_ url: URL, _ text: String) throws -> [[String]] {
        let db = try LightroomCatalog.Database(url)
        defer { db.close() }
        return try db.query(text).map { $0.map { $0.map { "\($0)" } ?? "NULL" } }
    }

    private func mark(_ name: String, _ time: String) -> LightroomMarks.Mark {
        LightroomMarks.Mark(name: name, captureTime: time, path: "/x/\(name)")
    }

    func testAddsTheMatchingMasterPhotoTheWayLightroomWouldAndOnlyOnce() throws {
        var synced: [String: Int] = [:]
        let marks = [mark("DSCF8432.RAF", "2026-06-14T18:56:10"),
                     mark("XT5Y5107.RAF", "2026-05-25T22:13:04"),
                     mark("NOTYET.RAF", "2026-12-01T10:00:00")]
        let result = try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer", marks: marks, synced: &synced)
        XCTAssertEqual(result, .init(added: 2, removed: 0, pending: 1))
        XCTAssertEqual(synced, ["DSCF8432.RAF@2026-06-14T18:56:10": 21, "XT5Y5107.RAF@2026-05-25T22:13:04": 23],
                       "the virtual copy (24) and the other shoot's XT5Y5107 (22) are left alone")

        XCTAssertEqual(try rows("SELECT id_local, genealogy, typeof(imageCount), typeof(parent), typeof(systemOnly), name FROM AgLibraryCollection"),
                       [["1001", "/41001", "null", "null", "real", "raw-viewer"]])
        XCTAssertEqual(try rows("SELECT typeof(content), owningModule FROM AgLibraryCollectionContent ORDER BY id_local"),
                       [["null", "com.adobe.ag.library.filter"], ["text", "com.adobe.ag.library.sortType"],
                        ["text", "com.adobe.ag.library.sortDirection"]])
        XCTAssertEqual(try rows("SELECT image, typeof(pick), typeof(positionInCollection) FROM AgLibraryCollectionImage ORDER BY image"),
                       [["21", "real", "null"], ["23", "real", "null"]])
        XCTAssertEqual(try rows("SELECT typeof(value), value FROM Adobe_variablesTable"), [["real", "1006.0"]], "one collection, three content rows, two photos")
        XCTAssertEqual(try rows("SELECT count(*), min(changeCounter) FROM AgLibraryCollectionImageChangeCounter"), [["2", "502"]])

        let again = try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer", marks: marks, synced: &synced)
        XCTAssertEqual(again, .init(added: 0, removed: 0, pending: 1))
        XCTAssertEqual(try rows("SELECT count(*) FROM AgLibraryCollectionImage"), [["2"]])
    }

    func testUnmarkedPhotosLeaveAndPhotosRemovedInLightroomStayOut() throws {
        var synced: [String: Int] = [:]
        let a = mark("DSCF8432.RAF", "2026-06-14T18:56:10")
        let b = mark("XT5Y5107.RAF", "2026-05-25T22:13:04")
        _ = try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer", marks: [a, b], synced: &synced)

        // Removed by hand in Lightroom: stays synced, so it is not added back.
        try sql("DELETE FROM AgLibraryCollectionImage WHERE image = 21")
        let unchanged = try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer", marks: [a, b], synced: &synced)
        XCTAssertEqual(unchanged, .init())

        let result = try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer", marks: [a], synced: &synced)
        XCTAssertEqual(result, .init(added: 0, removed: 1, pending: 0))
        XCTAssertEqual(try rows("SELECT count(*) FROM AgLibraryCollectionImage"), [["0"]])
        XCTAssertEqual(try rows("SELECT count(*) FROM AgLibraryCollectionImageChangeCounter WHERE image = 23"), [["0"]])
        XCTAssertEqual(synced.keys.sorted(), [a.key])
    }

    func testNothingIsWrittenWhileLightroomHasTheCatalogOpen() throws {
        FileManager.default.createFile(atPath: catalog.path + ".lock", contents: Data())
        var synced: [String: Int] = [:]
        XCTAssertThrowsError(try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer",
                                                       marks: [mark("DSCF8432.RAF", "2026-06-14T18:56:10")], synced: &synced)) {
            XCTAssertEqual($0 as? LightroomCatalog.Failure, .lightroomOpen)
        }
        XCTAssertTrue(synced.isEmpty)
        XCTAssertEqual(try rows("SELECT count(*) FROM AgLibraryCollection"), [["0"]])
    }

    func testLeavesNoWalFilesAndKeepsThreeDailyBackups() throws {
        var synced: [String: Int] = [:]
        let day: TimeInterval = 86_400
        for index in 0..<5 {
            synced = [:]
            try sql("DELETE FROM AgLibraryCollectionImage; DELETE FROM AgLibraryCollectionImageChangeCounter;")
            _ = try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer",
                                          marks: [mark("DSCF8432.RAF", "2026-06-14T18:56:10")], synced: &synced,
                                          now: Date(timeIntervalSince1970: 1_800_000_000 + Double(index) * day))
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertFalse(files.contains { $0.hasSuffix("-wal") || $0.hasSuffix("-shm") }, "\(files)")
        XCTAssertEqual(files.filter { $0.contains(".before-raw-viewer-") }.count, 3)
    }

    func testRefusesACatalogWithAnUnexpectedLayout() throws {
        try sql("UPDATE Adobe_variablesTable SET value = '1000.0'")
        var synced: [String: Int] = [:]
        XCTAssertThrowsError(try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer",
                                                       marks: [mark("DSCF8432.RAF", "2026-06-14T18:56:10")], synced: &synced)) {
            guard case .unexpectedSchema = $0 as? LightroomCatalog.Failure else { return XCTFail("\($0)") }
        }
    }

    func testACatalogWithoutAnyMarkedPhotoIsNeitherBackedUpNorChanged() throws {
        var synced: [String: Int] = [:]
        let result = try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer",
                                               marks: [mark("OTHERYEAR.RAF", "2024-01-01T10:00:00")], synced: &synced)
        XCTAssertEqual(result, .init(added: 0, removed: 0, pending: 1))
        XCTAssertEqual(try rows("SELECT count(*) FROM AgLibraryCollection"), [["0"]])
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files, ["catalog-2026.lrcat"])
    }

    /// `lightroom-synced.tsv` lost (or from before catalogs were tracked): the photos already in
    /// the collection are remembered again, not counted as added.
    func testAPhotoAlreadyInTheCollectionIsNotAddedTwice() throws {
        var synced: [String: Int] = [:]
        let marks = [mark("DSCF8432.RAF", "2026-06-14T18:56:10")]
        _ = try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer", marks: marks, synced: &synced)
        synced = [:]
        let again = try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer", marks: marks, synced: &synced)
        XCTAssertEqual(again, .init())
        XCTAssertEqual(synced, ["DSCF8432.RAF@2026-06-14T18:56:10": 21])
        XCTAssertEqual(try rows("SELECT count(*) FROM AgLibraryCollectionImage"), [["1"]])
    }

    func testFileNamesMatchRegardlessOfCase() throws {
        var synced: [String: Int] = [:]
        let result = try LightroomCatalog.sync(catalog: catalog, collection: "raw-viewer",
                                               marks: [mark("dscf8432.raf", "2026-06-14T18:56:10")], synced: &synced)
        XCTAssertEqual(result.added, 1)
    }

    func testKnownCatalogsAreTheCurrentOnePlusTheRecentOnesThatExist() {
        let recent = """
            recentLibraries = {
            \t"/P/catalog-2025/catalog-2025.lrcat",
            \t"/P/catalog-2026/catalog-2026.lrcat",
            \t"/P/gone/gone.lrcat",
            }
            """
        let existing: Set<String> = ["/P/catalog-2025/catalog-2025.lrcat", "/P/catalog-2026/catalog-2026.lrcat"]
        let urls = LightroomCatalog.catalogs(current: "/P/catalog-2026/catalog-2026.lrcat", recent: recent,
                                             exists: existing.contains)
        XCTAssertEqual(urls.map(\.path), ["/P/catalog-2026/catalog-2026.lrcat", "/P/catalog-2025/catalog-2025.lrcat"])
        XCTAssertEqual(LightroomCatalog.catalogs(current: nil, recent: nil), [])
    }

    func testSuggestsTheCatalogNamedAfterTheYearElseTheOpenOneElseTheFirst() {
        let c2026 = URL(fileURLWithPath: "/P/catalog-2026/catalog-2026.lrcat")
        let c2024 = URL(fileURLWithPath: "/P/catalog-2024/catalog-2024.lrcat")
        let c2023 = URL(fileURLWithPath: "/P/catalog-2023/catalog-2023.lrcat")
        let catalogs = [c2026, c2024, c2023]
        let open2024: (URL) -> Bool = { $0 == c2024 }
        XCTAssertEqual(LightroomCatalog.suggested(forYear: 2023, in: catalogs, isOpen: open2024), c2023)
        XCTAssertEqual(LightroomCatalog.suggested(forYear: 2027, in: catalogs, isOpen: open2024), c2024)
        XCTAssertEqual(LightroomCatalog.suggested(forYear: 2027, in: catalogs, isOpen: { _ in false }), c2026)
        XCTAssertNil(LightroomCatalog.suggested(forYear: 2026, in: []))
        XCTAssertEqual(LightroomCatalog.name(c2026), "catalog-2026")
    }
}

/// One catalog per year: every photo goes into the collection of the catalog it is in.
final class LightroomSyncCatalogsTests: XCTestCase {
    private var dir: URL!
    private var y2025: URL!
    private var y2026: URL!
    private var marks: LightroomMarks!

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lrcats-\(UUID().uuidString)", isDirectory: true)
        for year in ["2025", "2026"] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(year), withIntermediateDirectories: true)
        }
        y2025 = dir.appendingPathComponent("2025/catalog-2025.lrcat")
        y2026 = dir.appendingPathComponent("2026/catalog-2026.lrcat")
        // The same image id 21 in both catalogs, for different photos.
        try LightroomCatalogTests.makeCatalog(y2025, files: [(11, "A.RAF", 1)], images: "(21, '2025-07-01T10:00:00', NULL, 11)")
        try LightroomCatalogTests.makeCatalog(y2026, files: [(11, "B.RAF", 1)], images: "(21, '2026-07-01T10:00:00', NULL, 11)")
        marks = LightroomMarks(file: dir.appendingPathComponent("support/lightroom-marks.tsv"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func setMarks(_ lines: [String]) throws {
        try FileManager.default.createDirectory(at: marks.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (lines.joined(separator: "\n") + "\n").write(to: marks.file, atomically: true, encoding: .utf8)
        marks = LightroomMarks(file: marks.file)
    }

    private func collection(_ url: URL) throws -> [[String]] {
        try LightroomCatalogTests.rows(url, "SELECT image FROM AgLibraryCollectionImage ORDER BY image")
    }

    func testEachPhotoGoesIntoItsOwnCatalogAndUnmarkingTouchesOnlyThatOne() throws {
        try setMarks(["A.RAF\t2025-07-01T10:00:00\t/x/A.RAF", "B.RAF\t2026-07-01T10:00:00\t/x/B.RAF"])
        XCTAssertEqual(LightroomSync.run(.launch, marks: marks, catalogs: [y2026, y2025]), "Lightroom \u{201C}raw-viewer\u{201D}: 2 added")
        XCTAssertEqual(try collection(y2025), [["21"]])
        XCTAssertEqual(try collection(y2026), [["21"]])
        XCTAssertEqual(marks.loadSynced(), [y2025.path: ["A.RAF@2025-07-01T10:00:00": 21],
                                            y2026.path: ["B.RAF@2026-07-01T10:00:00": 21]])

        // A is unmarked while Lightroom has 2026 open: 2025 loses A, 2026 keeps B.
        try setMarks(["B.RAF\t2026-07-01T10:00:00\t/x/B.RAF"])
        FileManager.default.createFile(atPath: y2026.path + ".lock", contents: Data())
        XCTAssertEqual(LightroomSync.run(.mark, marks: marks, catalogs: [y2026, y2025]), "Lightroom \u{201C}raw-viewer\u{201D}: 1 removed")
        XCTAssertEqual(try collection(y2025), [])
        XCTAssertEqual(try collection(y2026), [["21"]])
    }

    func testAMarkInNoCatalogWaitsForTheImport() throws {
        try setMarks(["C.RAF\t2026-08-01T10:00:00\t/x/C.RAF"])
        XCTAssertEqual(LightroomSync.run(.mark, marks: marks, catalogs: [y2026, y2025]),
                       "Marked \u{00B7} goes into \u{201C}raw-viewer\u{201D} once imported")
        FileManager.default.createFile(atPath: y2026.path + ".lock", contents: Data())
        XCTAssertEqual(LightroomSync.run(.mark, marks: marks, catalogs: [y2026, y2025]),
                       "Marked \u{00B7} goes into \u{201C}raw-viewer\u{201D} when Lightroom quits")
        XCTAssertNil(LightroomSync.run(.launch, marks: marks, catalogs: [y2026, y2025]))

        try FileManager.default.removeItem(atPath: y2026.path + ".lock")
        try LightroomCatalogTests.sql(y2026, "INSERT INTO AgLibraryFile VALUES (12, 'C', 'RAF', 'c.raf', 1); INSERT INTO Adobe_images VALUES (22, '2026-08-01T10:00:00', NULL, 12);")
        XCTAssertEqual(LightroomSync.run(.lightroomQuit, marks: marks, catalogs: [y2026, y2025]), "Lightroom \u{201C}raw-viewer\u{201D}: 1 added")
        XCTAssertEqual(try collection(y2026), [["22"]])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: y2025.deletingLastPathComponent().path), ["catalog-2025.lrcat"],
                       "2025 has none of the photos: no backup, no collection")
    }

    func testSyncedLinesWithoutACatalogAreDropped() throws {
        try FileManager.default.createDirectory(at: marks.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "# old\nA.RAF@2025-07-01T10:00:00\t21\n".write(to: marks.syncedFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(marks.loadSynced(), [:])
    }
}
