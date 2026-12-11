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
        try sql("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE Adobe_variablesTable (id_local INTEGER PRIMARY KEY, id_global UNIQUE NOT NULL, name, type, value NOT NULL DEFAULT '');
            CREATE TABLE AgLibraryFile (id_local INTEGER PRIMARY KEY, baseName NOT NULL DEFAULT '', extension NOT NULL DEFAULT '', folder INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE Adobe_images (id_local INTEGER PRIMARY KEY, captureTime, masterImage INTEGER, rootFile INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE AgLibraryCollection (id_local INTEGER PRIMARY KEY, creationId NOT NULL DEFAULT '', genealogy NOT NULL DEFAULT '', imageCount, name NOT NULL DEFAULT '', parent INTEGER, systemOnly NOT NULL DEFAULT '');
            CREATE TABLE AgLibraryCollectionContent (id_local INTEGER PRIMARY KEY, collection INTEGER NOT NULL DEFAULT 0, content, owningModule);
            CREATE TABLE AgLibraryCollectionChangeCounter (collection PRIMARY KEY, changeCounter DEFAULT 0, lastSyncedChangeCounter DEFAULT 0);
            CREATE TABLE AgLibraryCollectionImage (id_local INTEGER PRIMARY KEY, collection INTEGER NOT NULL DEFAULT 0, image INTEGER NOT NULL DEFAULT 0, pick NOT NULL DEFAULT 0, positionInCollection);
            CREATE TABLE AgLibraryCollectionImageChangeCounter (collectionImage PRIMARY KEY, collection NOT NULL, image NOT NULL, changeCounter DEFAULT 0, lastSyncedChangeCounter DEFAULT 0);
            INSERT INTO Adobe_variablesTable VALUES (1, 'A', 'Adobe_entityIDCounter', NULL, 1000.0);
            INSERT INTO AgLibraryCollectionChangeCounter VALUES (7, 500, 0);
            INSERT INTO AgLibraryFile VALUES (11, 'DSCF8432', 'RAF', 1), (12, 'XT5Y5107', 'RAF', 1), (13, 'XT5Y5107', 'RAF', 2);
            INSERT INTO Adobe_images VALUES
              (21, '2026-06-14T18:56:10.450', NULL, 11),
              (22, '2026-03-07T23:05:56', NULL, 12),
              (23, '2026-05-25T22:13:04', NULL, 13),
              (24, '2026-05-25T22:13:04', 23, 13);
            """)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func sql(_ text: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(catalog.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var persist: Int32 = 0
        sqlite3_file_control(db, "main", SQLITE_FCNTL_PERSIST_WAL, &persist)
        guard sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK else {
            throw LightroomCatalog.Failure.sqlite(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func rows(_ text: String) throws -> [[String]] {
        let db = try LightroomCatalog.Database(catalog)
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
}
