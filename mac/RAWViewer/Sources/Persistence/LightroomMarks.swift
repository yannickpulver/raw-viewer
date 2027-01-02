import Foundation

/// Photos marked with `P` for the Lightroom Classic collection "raw-viewer".
///
/// A tab-separated list that `LightroomSync` writes into the Lightroom catalogs while
/// Lightroom has them closed. A photo is identified by file name and capture time, not by path, so
/// a mark still finds its photo after the shoot moved (Desktop → SSD) and was imported from
/// there. The path is written along for people reading the file. Next to it,
/// `lightroom-synced.tsv` remembers which marks are already in which catalog's collection.
///
/// ```
/// # comment lines start with #
/// DSCF8432.RAF<TAB>2026-06-14T18:56:10<TAB>/Volumes/SSD/2026.06.12 - Ireland/DSCF8432.RAF
/// ```
public final class LightroomMarks: @unchecked Sendable {
    public static let shared = LightroomMarks()

    public static let collectionName = "raw-viewer"

    public struct Mark: Equatable, Sendable {
        public let name: String
        /// Local wall-clock capture time, `yyyy-MM-ddTHH:mm:ss`, as EXIF and Lightroom show it.
        public let captureTime: String
        public let path: String

        public var key: String { LightroomMarks.key(name: name, captureTime: captureTime) }
    }

    public let file: URL
    public var syncedFile: URL { file.deletingLastPathComponent().appendingPathComponent("lightroom-synced.tsv") }
    private let lock = NSLock()
    /// By `key`. `nil` until first read.
    private var marks: [String: Mark]?

    public init(file: URL = AppPaths.lightroomMarksFile) {
        self.file = file
    }

    /// The capture date in the scanner's time zone (EXIF is parsed as local time), so it
    /// reads back as the wall-clock time the camera wrote.
    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        return formatter
    }()

    public static func key(name: String, captureTime: String) -> String { "\(name)@\(captureTime)" }

    public static func mark(for file: MediaFile) -> Mark {
        Mark(name: file.name, captureTime: timeFormatter.string(from: file.captureDate), path: file.url.path)
    }

    /// Re-reads the file, then answers which of `files` are marked.
    public func marked(in files: [MediaFile]) -> Set<URL> {
        lock.lock()
        defer { lock.unlock() }
        marks = Self.read(file)
        let current = marks ?? [:]
        return Set(files.filter { current[Self.mark(for: $0).key] != nil }.map(\.url))
    }

    public func contains(_ file: MediaFile) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return loaded()[Self.mark(for: file).key] != nil
    }

    /// Re-reads the file: another program may have added marks.
    public var all: [Mark] {
        lock.lock()
        defer { lock.unlock() }
        let current = Self.read(file)
        marks = current
        return current.values.sorted { ($0.captureTime, $0.name) < ($1.captureTime, $1.name) }
    }

    /// Adds or removes the marks and writes the file. Returns `false` when the write failed.
    @discardableResult
    public func set(_ files: [MediaFile], marked: Bool) -> Bool {
        set(files.map(Self.mark(for:)), marked: marked)
    }

    /// Starts from the file, not from what was read earlier, so marks another program added in
    /// the meantime stay.
    @discardableResult
    public func set(_ changed: [Mark], marked: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var current = Self.read(file)
        for mark in changed {
            current[mark.key] = marked ? mark : nil
        }
        marks = current
        return Self.write(current, to: file)
    }

    private func loaded() -> [String: Mark] {
        if let marks { return marks }
        let read = Self.read(file)
        marks = read
        return read
    }

    // MARK: - Synced state

    /// Catalog path → mark key → Lightroom image id, for every mark already written into that
    /// catalog's collection. Image ids are per catalog. Lines from before there was a catalog
    /// column are dropped: the next sync finds those photos again and adding is idempotent.
    public func loadSynced() -> [String: [String: Int]] {
        guard let text = try? String(contentsOf: syncedFile, encoding: .utf8) else { return [:] }
        var result: [String: [String: Int]] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t")
            if fields.count == 3, let id = Int(fields[2]) { result[String(fields[0]), default: [:]][String(fields[1])] = id }
        }
        return result
    }

    @discardableResult
    public func saveSynced(_ synced: [String: [String: Int]]) -> Bool {
        let lines = synced.sorted { $0.key < $1.key }.flatMap { catalog, entries in
            entries.sorted { $0.key < $1.key }.map { "\(catalog)\t\($0.key)\t\($0.value)" }
        }
        let text = (["# RAW Viewer: marks already in the Lightroom collection (catalog, key, image id)."] + lines)
            .joined(separator: "\n") + "\n"
        AppPaths.ensureDirectory(syncedFile.deletingLastPathComponent())
        return (try? text.write(to: syncedFile, atomically: true, encoding: .utf8)) != nil
    }

    // MARK: - File format

    private static let header = """
        # RAW Viewer: photos marked with P for the Lightroom collection "\(collectionName)".
        # Written into the Lightroom catalog while Lightroom is closed. One photo per line:
        # file name, capture time (local), path. Separated by tabs.
        """

    static func read(_ url: URL) -> [String: Mark] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var result: [String: Mark] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 2, !fields[0].isEmpty, !fields[1].isEmpty else { continue }
            let mark = Mark(name: fields[0], captureTime: fields[1], path: fields.count > 2 ? fields[2] : "")
            result[mark.key] = mark
        }
        return result
    }

    static func write(_ marks: [String: Mark], to url: URL) -> Bool {
        func clean(_ value: String) -> String {
            value.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        }
        let lines = marks.values
            .sorted { ($0.captureTime, $0.name) < ($1.captureTime, $1.name) }
            .map { "\(clean($0.name))\t\(clean($0.captureTime))\t\(clean($0.path))" }
        let text = ([header] + lines).joined(separator: "\n") + "\n"
        AppPaths.ensureDirectory(url.deletingLastPathComponent())
        return (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil
    }
}
