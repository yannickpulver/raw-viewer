import Foundation
import SQLite3

/// Writes the collection "raw-viewer" straight into the Lightroom Classic catalogs (`.lrcat`,
/// SQLite), each only while Lightroom has it closed. With one catalog per year, a photo goes
/// into the collection of the catalog it was imported into.
///
/// The catalog format is undocumented, so this mirrors exactly what Lightroom writes for a
/// collection it creates itself, value types included: a REAL stored as TEXT
/// (`Adobe_entityIDCounter`, `systemOnly`) makes Lightroom report the catalog as corrupt.
/// Every write is preceded by a daily backup next to the catalog.
public enum LightroomCatalog {
    public static let lightroomBundleIdentifier = "com.adobe.LightroomClassicCC7"
    static let collectionType = "com.adobe.ag.library.collection"

    public struct Result: Equatable, Sendable {
        public var added = 0
        public var removed = 0
        /// Marks whose photo is not in the catalog (yet).
        public var pending = 0
    }

    public enum Failure: Error, Equatable {
        case lightroomOpen
        case unexpectedSchema(String)
        case sqlite(String)
        case backup(String)
    }

    /// Every catalog Lightroom knows that exists: the one it opens on start (`libraryToLoad20`)
    /// and its recent catalogs (`recentLibraries20`, a plist-ish text of quoted paths).
    public static func knownCatalogURLs() -> [URL] {
        let defaults = UserDefaults(suiteName: lightroomBundleIdentifier)
        return catalogs(current: defaults?.string(forKey: "libraryToLoad20"),
                        recent: defaults?.string(forKey: "recentLibraries20"))
    }

    static func catalogs(current: String?, recent: String?,
                         exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [URL] {
        let quoted = (recent ?? "").split(separator: "\"", omittingEmptySubsequences: false)
            .enumerated().filter { $0.offset % 2 == 1 }.map { String($0.element) }
        var seen = Set<String>()
        return ([current].compactMap { $0 } + quoted)
            .filter { $0.hasSuffix(".lrcat") && exists($0) && seen.insert($0).inserted }
            .map { URL(fileURLWithPath: $0) }
    }

    /// Lightroom keeps `<catalog>.lock` next to a catalog while it has it open.
    public static func isOpen(_ catalog: URL) -> Bool {
        FileManager.default.fileExists(atPath: catalog.path + ".lock")
    }

    /// The catalog's name as Lightroom shows it: the file name without `.lrcat`.
    public static func name(_ catalog: URL) -> String {
        catalog.deletingPathExtension().lastPathComponent
    }

    /// Where photos mostly taken in `year` belong. With one catalog per year that is the first
    /// one whose name has the year, else the one Lightroom has open, else the first known.
    public static func suggested(forYear year: Int, in catalogs: [URL],
                                 isOpen: (URL) -> Bool = { LightroomCatalog.isOpen($0) }) -> URL? {
        catalogs.first { name($0).contains(String(year)) } ?? catalogs.first(where: isOpen) ?? catalogs.first
    }

    /// Makes the collection match `marks`: adds the marks not in `synced` yet whose photo is in
    /// this catalog, takes out the photos of synced marks that are gone. `synced` (mark key →
    /// image id, for this catalog) is updated in place. A photo removed from the collection
    /// inside Lightroom stays synced, so it is not added again.
    ///
    /// Looks first, without writing: most marks belong to another catalog, and a catalog
    /// nothing changes in is neither backed up nor written. (A read-only connection can't open
    /// a WAL catalog that has no `-shm` file, which is how Lightroom leaves them.)
    public static func sync(catalog: URL,
                            collection name: String,
                            marks: [LightroomMarks.Mark],
                            synced: inout [String: Int],
                            now: Date = Date()) throws -> Result {
        let byKey = Dictionary(marks.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        let pending = byKey.filter { synced[$0.key] == nil }
        let gone = synced.filter { byKey[$0.key] == nil }
        guard !pending.isEmpty || !gone.isEmpty else { return Result() }
        guard !isOpen(catalog) else { throw Failure.lightroomOpen }

        var found: [String: Int] = [:]
        do {
            let db = try Database(catalog)
            defer { db.close() }
            try db.checkSchema()
            for (key, mark) in pending {
                if let image = try db.image(name: mark.name, captureTime: mark.captureTime) { found[key] = image }
            }
        }
        var result = Result(pending: pending.count - found.count)
        guard !found.isEmpty || !gone.isEmpty else { return result }
        guard !isOpen(catalog) else { throw Failure.lightroomOpen }

        try backup(catalog, now: now)
        let db = try Database(catalog)
        defer { db.close() }
        try db.exec("BEGIN IMMEDIATE")
        do {
            if !found.isEmpty {
                let collection = try db.collection(named: name)
                for (key, image) in found.sorted(by: { $0.key < $1.key }) {
                    if try db.add(image: image, to: collection) { result.added += 1 }
                    synced[key] = image
                }
            }
            if !gone.isEmpty, let collection = try db.existingCollection(named: name) {
                for image in gone.values {
                    if try db.remove(image: image, from: collection) { result.removed += 1 }
                }
            }
            for key in gone.keys { synced[key] = nil }
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
        return result
    }

    // MARK: - Backup

    static let backupPrefix = ".before-raw-viewer-"
    static let backupsKept = 3

    /// One copy per day, `<catalog>.before-raw-viewer-YYYYMMDD.lrcat`, the last three kept.
    /// On APFS the copy is a clone: instant, and it costs no space until the catalog changes.
    static func backup(_ catalog: URL, now: Date) throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let stem = catalog.deletingPathExtension().lastPathComponent
        let folder = catalog.deletingLastPathComponent()
        let target = folder.appendingPathComponent("\(stem)\(backupPrefix)\(formatter.string(from: now)).lrcat")
        let fm = FileManager.default
        if !fm.fileExists(atPath: target.path) {
            do { try fm.copyItem(at: catalog, to: target) } catch { throw Failure.backup(error.localizedDescription) }
        }
        let backups = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix(stem + backupPrefix) && $0.hasSuffix(".lrcat") }
            .sorted()
        for old in backups.dropLast(backupsKept) {
            try? fm.removeItem(at: folder.appendingPathComponent(old))
        }
    }

    // MARK: - SQLite

    final class Database {
        private var handle: OpaquePointer?

        init(_ url: URL) throws {
            guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
                let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
                sqlite3_close(handle)
                throw Failure.sqlite(message)
            }
            // The catalog runs in WAL mode, and Apple's SQLite keeps -wal / -shm files after the
            // last connection closes. Lightroom leaves none behind, so neither do we.
            var persist: Int32 = 0
            sqlite3_file_control(handle, "main", SQLITE_FCNTL_PERSIST_WAL, &persist)
            sqlite3_busy_timeout(handle, 2000)
        }

        func close() {
            sqlite3_close(handle)
            handle = nil
        }

        func exec(_ sql: String) throws {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
        }

        private func error() -> Failure { .sqlite(String(cString: sqlite3_errmsg(handle))) }

        /// Runs `sql` with integer / text / real / null bindings and returns every row.
        @discardableResult
        func query(_ sql: String, _ bindings: [Any?] = []) throws -> [[Any?]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw error() }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (offset, value) in bindings.enumerated() {
                let index = Int32(offset + 1)
                switch value {
                case let int as Int: sqlite3_bind_int64(statement, index, Int64(int))
                case let double as Double: sqlite3_bind_double(statement, index, double)
                case let text as String: sqlite3_bind_text(statement, index, text, -1, transient)
                default: sqlite3_bind_null(statement, index)
                }
            }
            var rows: [[Any?]] = []
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { throw error() }
                rows.append((0..<sqlite3_column_count(statement)).map { column -> Any? in
                    switch sqlite3_column_type(statement, column) {
                    case SQLITE_INTEGER: return Int(sqlite3_column_int64(statement, column))
                    case SQLITE_FLOAT: return sqlite3_column_double(statement, column)
                    case SQLITE_TEXT: return String(cString: sqlite3_column_text(statement, column))
                    case SQLITE_BLOB:
                        guard let bytes = sqlite3_column_blob(statement, column) else { return nil }
                        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
                    default: return nil
                    }
                })
            }
            return rows
        }

        /// Refuses catalogs that don't look like the layout this was built against (Lightroom
        /// Classic 15), rather than guessing.
        func checkSchema() throws {
            let expected: [String: [String]] = [
                "Adobe_variablesTable": ["name", "value"],
                "Adobe_images": ["id_local", "rootFile", "captureTime", "masterImage"],
                "AgLibraryFile": ["id_local", "baseName", "extension", "lc_idx_filename"],
                "AgLibraryCollection": ["id_local", "creationId", "genealogy", "imageCount", "name", "parent", "systemOnly"],
                "AgLibraryCollectionContent": ["id_local", "collection", "content", "owningModule"],
                "AgLibraryCollectionChangeCounter": ["collection", "changeCounter", "lastSyncedChangeCounter"],
                "AgLibraryCollectionImage": ["id_local", "collection", "image", "pick", "positionInCollection"],
                "AgLibraryCollectionImageChangeCounter": ["collectionImage", "collection", "image", "changeCounter", "lastSyncedChangeCounter"],
            ]
            for (table, columns) in expected {
                let present = Set(try query("PRAGMA table_info(\(table))").compactMap { $0[1] as? String })
                let missing = columns.filter { !present.contains($0) }
                guard missing.isEmpty else {
                    throw Failure.unexpectedSchema("\(table) lacks \(missing.joined(separator: ", "))")
                }
            }
            let counter = try query("SELECT typeof(value) FROM Adobe_variablesTable WHERE name = 'Adobe_entityIDCounter'")
            guard counter.first?.first as? String == "real" else {
                throw Failure.unexpectedSchema("Adobe_entityIDCounter is not a REAL")
            }
        }

        /// Lightroom hands out `id_local`s from one catalog-wide counter, stored as REAL.
        private func nextID() throws -> Int {
            let rows = try query("SELECT value FROM Adobe_variablesTable WHERE name = 'Adobe_entityIDCounter'")
            guard let value = rows.first?.first as? Double else { throw Failure.unexpectedSchema("no entity counter") }
            let next = Int(value) + 1
            try query("UPDATE Adobe_variablesTable SET value = ? WHERE name = 'Adobe_entityIDCounter'", [Double(next)])
            return next
        }

        private func nextChange() throws -> Int {
            let rows = try query("""
                SELECT max(c) FROM (SELECT max(changeCounter) c FROM AgLibraryCollectionChangeCounter
                UNION ALL SELECT max(changeCounter) FROM AgLibraryCollectionImageChangeCounter)
                """)
            return ((rows.first?.first as? Int) ?? 0) + 1
        }

        func existingCollection(named name: String) throws -> Int? {
            try query("SELECT id_local FROM AgLibraryCollection WHERE name = ? AND parent IS NULL AND creationId = ?",
                      [name, LightroomCatalog.collectionType]).first?.first as? Int
        }

        /// The top-level collection, created the way Lightroom creates one when missing.
        func collection(named name: String) throws -> Int {
            if let id = try existingCollection(named: name) { return id }
            let id = try nextID()
            let digits = String(id)
            try query("""
                INSERT INTO AgLibraryCollection (id_local, creationId, genealogy, imageCount, name, parent, systemOnly)
                VALUES (?, ?, ?, NULL, ?, NULL, ?)
                """, [id, LightroomCatalog.collectionType, "/\(digits.count)\(digits)", name, 0.0])
            for (content, module) in [(nil, "com.adobe.ag.library.filter"),
                                      ("captureTime", "com.adobe.ag.library.sortType"),
                                      ("ascending", "com.adobe.ag.library.sortDirection")] as [(String?, String)] {
                try query("INSERT INTO AgLibraryCollectionContent (id_local, collection, content, owningModule) VALUES (?, ?, ?, ?)",
                          [try nextID(), id, content, module])
            }
            try query("INSERT INTO AgLibraryCollectionChangeCounter (collection, changeCounter, lastSyncedChangeCounter) VALUES (?, ?, 0)",
                      [id, try nextChange()])
            return id
        }

        /// The master photo with this file name taken at this second, if exactly one. Goes
        /// through Lightroom's index on the lower-cased file name (`lc_idx_filename`).
        func image(name: String, captureTime: String) throws -> Int? {
            let rows = try query("""
                SELECT i.id_local FROM AgLibraryFile f JOIN Adobe_images i ON i.rootFile = f.id_local
                WHERE f.lc_idx_filename = ? AND i.masterImage IS NULL
                  AND (i.captureTime = ? OR i.captureTime LIKE ?)
                """, [name.lowercased(), captureTime, captureTime + ".%"])
            return rows.count == 1 ? rows[0][0] as? Int : nil
        }

        /// `false` when the photo was in the collection already.
        @discardableResult
        func add(image: Int, to collection: Int) throws -> Bool {
            let exists = try query("SELECT 1 FROM AgLibraryCollectionImage WHERE collection = ? AND image = ?", [collection, image])
            guard exists.isEmpty else { return false }
            let id = try nextID()
            try query("INSERT INTO AgLibraryCollectionImage (id_local, collection, image, pick, positionInCollection) VALUES (?, ?, ?, ?, NULL)",
                      [id, collection, image, 0.0])
            try query("""
                INSERT INTO AgLibraryCollectionImageChangeCounter (collectionImage, collection, image, changeCounter, lastSyncedChangeCounter)
                VALUES (?, ?, ?, ?, 0)
                """, [id, collection, image, try nextChange()])
            return true
        }

        /// `false` when the photo was not in the collection (anymore).
        func remove(image: Int, from collection: Int) throws -> Bool {
            let rows = try query("SELECT id_local FROM AgLibraryCollectionImage WHERE collection = ? AND image = ?", [collection, image])
            guard !rows.isEmpty else { return false }
            for row in rows {
                try query("DELETE FROM AgLibraryCollectionImageChangeCounter WHERE collectionImage = ?", [row[0]])
                try query("DELETE FROM AgLibraryCollectionImage WHERE id_local = ?", [row[0]])
            }
            return true
        }
    }
}
