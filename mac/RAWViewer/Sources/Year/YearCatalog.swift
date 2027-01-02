import Foundation

/// One photo of a year, as the Lightroom catalog knows it. The file itself may be on a drive that
/// is not connected: the year view only ever shows stored previews.
struct YearPhoto: Equatable, Sendable {
    /// Lightroom's `id_local` of the original; also the name of its stored previews.
    let id: Int
    let name: String
    let folder: String
    /// Local wall-clock time, `yyyy-MM-ddTHH:mm:ss`, as in `LightroomMarks`.
    let capture: String
    var stars: Int
    var edited: Bool
    /// Width / height of the stored preview.
    var aspect: Double = 1.5
    /// The image whose Lightroom preview shows the edit: a virtual copy, or the photo itself.
    var preview: Int

    init(id: Int, name: String, folder: String, capture: String, stars: Int, edited: Bool) {
        self.id = id
        self.name = name
        self.folder = folder
        self.capture = capture
        self.stars = stars
        self.edited = edited
        preview = id
    }

    var day: Substring { capture.prefix(10) }
    var month: Substring { capture.prefix(7) }
    var mark: LightroomMarks.Mark { .init(name: name, captureTime: capture, path: folder + name) }
}

/// Reads every photo of a year from a Lightroom catalog. Never touches the catalog itself: it
/// works on a copy, which on APFS is a clone (instant, no extra space) and also works while
/// Lightroom has the catalog open.
enum YearCatalog {
    private static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "avi"]

    /// Opens a copy of an SQLite file, made in `folder`.
    static func openCopy(of file: URL, in folder: URL) throws -> LightroomCatalog.Database {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: copy)
        let wal = URL(fileURLWithPath: file.path + "-wal")
        if FileManager.default.fileExists(atPath: wal.path) {
            try FileManager.default.copyItem(at: wal, to: URL(fileURLWithPath: copy.path + "-wal"))
        }
        return try LightroomCatalog.Database(copy)
    }

    /// Where copies live while they are read. The first use clears what a crash left behind.
    static let copies: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-copies", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        return folder
    }()

    private static func read<T>(_ catalog: URL, _ body: (LightroomCatalog.Database) throws -> T) throws -> T {
        let folder = copies.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try openCopy(of: catalog, in: folder)
        defer { db.close() }
        return try body(db)
    }

    // MARK: - Years

    struct Year: Equatable, Sendable {
        let name: String
        /// The catalog with the most photos of that year.
        let catalog: URL
        let count: Int
    }

    /// Fewer photos than this are a camera with a wrong date, not a year.
    private static let yearMinimum = 50

    /// The years in these catalogs, newest first.
    static func years(in catalogs: [URL]) -> [Year] {
        largest(catalogs.flatMap { catalog in
            let rows = try? read(catalog) {
                try $0.query("SELECT substr(captureTime, 1, 4), count(*) FROM Adobe_images WHERE masterImage IS NULL GROUP BY 1")
            }
            return (rows ?? []).compactMap { row in
                text(row[0]).map { Year(name: $0, catalog: catalog, count: int(row[1]) ?? 0) }
            }
        })
    }

    static func largest(_ found: [Year]) -> [Year] {
        var best: [String: Year] = [:]
        for year in found where year.count >= yearMinimum && (Int(year.name) ?? 0) >= 1990 && year.name.count == 4 {
            if year.count > best[year.name]?.count ?? 0 { best[year.name] = year }
        }
        return best.values.sorted { $0.name > $1.name }
    }

    /// The photo that stands for a year on the start screen: the newest of the best rated ones that
    /// has a preview and is wide enough for a tile.
    static func cover(of year: Year, previews: [Int: Double]) -> Int? {
        let rows = try? read(year.catalog) {
            try $0.query("SELECT id_local FROM Adobe_images WHERE rating > 0 AND captureTime LIKE ? ORDER BY rating DESC, captureTime DESC",
                         [year.name + "-%"])
        }
        return cover((rows ?? []).compactMap { int($0[0]) }, previews: previews)
    }

    static func cover(_ best: [Int], previews: [Int: Double]) -> Int? {
        func isWide(_ id: Int) -> Bool { previews[id].map { (1.2...2).contains($0) } ?? false }
        return best.first(where: isWide) ?? previews.keys.sorted(by: >).first(where: isWide) ?? previews.keys.max()
    }

    // MARK: - Photos

    /// - Parameter previews: the stored preview sizes by photo id.
    static func photos(in catalog: URL, year: String,
                       previews: [Int: Double]) throws -> (photos: [YearPhoto], missing: [YearPhoto]) {
        let rows = try read(catalog) {
            try $0.query("""
                SELECT i.id_local, i.masterImage, rf.absolutePath || fo.pathFromRoot, f.baseName, f.extension,
                       i.captureTime, i.rating, ds.hasDevelopAdjustmentsEx
                FROM Adobe_images i
                JOIN AgLibraryFile f ON f.id_local = i.rootFile
                JOIN AgLibraryFolder fo ON fo.id_local = f.folder
                JOIN AgLibraryRootFolder rf ON rf.id_local = fo.rootFolder
                LEFT JOIN Adobe_imageDevelopSettings ds ON ds.image = i.id_local
                WHERE i.captureTime LIKE ?
                """, [year + "-%"])
        }
        return merge(rows, previews: previews)
    }

    /// One entry per original. Stars and edits on a virtual copy count for its original; the same
    /// photo imported twice appears once. `missing` are the ones without a stored preview.
    static func merge(_ rows: [[Any?]], previews: [Int: Double]) -> (photos: [YearPhoto], missing: [YearPhoto]) {
        var copies: [Int: (stars: Int, edited: Int?)] = [:]
        for row in rows {
            guard let master = int(row[1]) else { continue }
            let known = copies[master] ?? (0, nil)
            copies[master] = (max(known.stars, int(row[6]) ?? 0), known.edited ?? ((int(row[7]) ?? 0) > 0 ? int(row[0]) : nil))
        }
        var found: [String: YearPhoto] = [:]
        for row in rows where int(row[1]) == nil {
            guard let id = int(row[0]), let capture = text(row[5]), capture.count >= 19 else { continue }
            let ext = text(row[4]) ?? ""
            guard !videoExtensions.contains(ext.lowercased()) else { continue }
            let copy = copies[id] ?? (0, nil)
            let edited = (int(row[7]) ?? 0) > 0
            var photo = YearPhoto(id: id, name: "\(text(row[3]) ?? "").\(ext)", folder: text(row[2]) ?? "",
                                  capture: String(capture.prefix(19)),
                                  stars: max(int(row[6]) ?? 0, copy.stars),
                                  edited: edited || copy.edited != nil)
            if !edited, let copy = copy.edited { photo.preview = copy }
            let key = photo.mark.key
            if let twin = found[key] {
                let stars = max(photo.stars, twin.stars), edited = photo.edited || twin.edited
                let has = previews[photo.id] != nil, twinHas = previews[twin.id] != nil
                if has == twinHas ? !photo.edited || twin.edited : twinHas { photo = twin }
                photo.stars = stars
                photo.edited = edited
            }
            found[key] = photo
        }
        var photos: [YearPhoto] = [], missing: [YearPhoto] = []
        for var photo in found.values {
            if let aspect = previews[photo.id] { photo.aspect = aspect; photos.append(photo) } else { missing.append(photo) }
        }
        func sorted(_ photos: [YearPhoto]) -> [YearPhoto] { photos.sorted { ($0.capture, $0.name) < ($1.capture, $1.name) } }
        return (sorted(photos), sorted(missing))
    }

    // MARK: - Folders

    /// `2026.04.17 …`, `2026-04 …` or `26.08 …`, but not a camera's `101_0423`. By hand, because a
    /// regular expression takes seconds for 50,000 photos.
    static func isDated(_ name: Substring) -> Bool {
        let text = Array(name.utf8.prefix(7))
        let digits = text.prefix { (48...57).contains($0) }.count
        let separators: [UInt8] = digits == 4 ? Array(".-_ ".utf8) : Array(".-:".utf8)
        guard digits == 4 ? text.starts(with: Array("19".utf8)) || text.starts(with: Array("20".utf8)) : digits == 2,
              text.count >= digits + 3, separators.contains(text[digits]) else { return false }
        return text[(digits + 1)...(digits + 2)].allSatisfy { (48...57).contains($0) }
    }

    /// The innermost folder that starts with a date, `2026.04.17 - Bern Walks`, else the last one,
    /// and the folder it is in.
    static func shoot(_ folder: String) -> (path: String, name: String, group: String) {
        let parts = folder.split(separator: "/")
        let index = parts.lastIndex(where: isDated) ?? parts.count - 1
        guard index >= 0 else { return ("/", "/", "/") }
        return ("/" + parts[...index].joined(separator: "/"), String(parts[index]), "/" + parts[..<index].joined(separator: "/"))
    }

    /// Lightroom stores numbers as INTEGER or REAL, and a base name like `0042` may come back as either.
    static func int(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        return (value as? Double).map { Int($0) }
    }

    private static func text(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        return int(value).map(String.init)
    }
}
