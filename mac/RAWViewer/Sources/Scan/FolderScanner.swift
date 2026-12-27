import AVFoundation
import Foundation
import ImageIO

/// Result of one recursive scan: the three sorted lists. Spec 03 §3.
public struct ScanResult: Sendable {
    public var raw: [MediaFile] = []
    public var jpeg: [MediaFile] = []
    public var video: [MediaFile] = []

    public var isEmpty: Bool { raw.isEmpty && jpeg.isEmpty && video.isEmpty }

    public func files(for mode: ViewMode) -> [MediaFile] {
        switch mode {
        case .all: return FolderScanner.sorted(raw + jpeg + video)
        case .raw: return raw
        case .jpeg: return jpeg
        case .video: return video
        }
    }
}

/// Single recursive walk producing all three lists. Spec 03 §2–§5.
public struct FolderScanner: Sendable {
    public enum ScanError: Error, LocalizedError {
        case notADirectory(URL)
        public var errorDescription: String? {
            switch self {
            case .notADirectory(let url): return "Not a directory: \(url.path)"
            }
        }
    }

    /// Bounded parallelism for capture-date extraction.
    static let dateConcurrency = 16

    /// Header reads block their thread, for long on a network drive. On their own queue they
    /// leave Swift's small thread pool to the decodes of the photos already on screen.
    private static let readQueue = DispatchQueue(label: "dev.yannickpulver.rawviewer.scan", attributes: .concurrent)

    /// How long a scan may take before it hands out its files with provisional dates.
    let provisionalDelay: TimeInterval
    /// Test hook: awaited after the provisional result, to hold a scan there.
    var afterProvisional: (@Sendable () async -> Void)?

    public init(provisionalDelay: TimeInterval = 0.15) {
        self.provisionalDelay = provisionalDelay
    }

    /// Walks `root` once, computes capture dates, sorts each list by `(date, path)`.
    /// `progress` is called on every 5th file and on the last one, with a 0...1 fraction.
    /// `provisional` is called at most once, when reading the dates takes longer than
    /// `provisionalDelay`: every file is there, those without a date yet sorted by mtime, which
    /// on a card and on a plain copy of it is the capture time.
    public func scan(root: URL, progress: (@Sendable (Double) -> Void)? = nil,
                     provisional: (@Sendable (ScanResult) async -> Void)? = nil) async throws -> ScanResult {
        let started = Date()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw ScanError.notADirectory(root)
        }

        let candidates = Self.walk(root: root)
        guard !candidates.isEmpty else { return ScanResult() }

        let cache = DateCache()
        // Also when cancelled half way: the dates read so far need no second read.
        defer { cache.save() }
        let total = candidates.count
        var provisional = provisional

        // Capture-date extraction is the expensive part, on a card or a network drive above
        // all, so it runs `Self.dateConcurrency` files at a time. Results are
        // written back by index, which keeps the input order — and therefore the sort — exactly
        // as deterministic as the sequential version was.
        var infos = [CaptureInfo?](repeating: nil, count: total)
        var completed = 0
        var next = 0

        try await withThrowingTaskGroup(of: (Int, CaptureInfo).self) { group in
            let initial = min(Self.dateConcurrency, total)
            while next < initial {
                let offset = next
                let candidate = candidates[offset]
                group.addTask {
                    try Task.checkCancellation()
                    return (offset, await Self.captureInfo(for: candidate.url,
                                                           kind: candidate.kind, cache: cache))
                }
                next += 1
            }
            while let (offset, info) = try await group.next() {
                infos[offset] = info
                completed += 1
                if completed % 5 == 0 || completed == total {
                    progress?(Double(completed) / Double(total))
                }
                try Task.checkCancellation()
                if let deliver = provisional, completed < total, Date().timeIntervalSince(started) > provisionalDelay {
                    provisional = nil
                    await deliver(Self.result(candidates, infos: infos, root: root))
                    await afterProvisional?()
                }
                if next < total {
                    let queued = next
                    let candidate = candidates[queued]
                    group.addTask {
                        try Task.checkCancellation()
                        return (queued, await Self.captureInfo(for: candidate.url,
                                                               kind: candidate.kind, cache: cache))
                    }
                    next += 1
                }
            }
        }

        return Self.result(candidates, infos: infos, root: root)
    }

    private static func result(_ candidates: [Candidate], infos: [CaptureInfo?], root: URL) -> ScanResult {
        var raw: [MediaFile] = []
        var jpeg: [MediaFile] = []
        var video: [MediaFile] = []
        for (offset, candidate) in candidates.enumerated() {
            let file = MediaFile(url: candidate.url,
                                 kind: candidate.kind,
                                 captureDate: infos[offset]?.date ?? candidate.modified,
                                 subfolder: subfolderName(for: candidate.url, root: root),
                                 exposure: infos[offset]?.exposure)
            switch candidate.kind {
            case .raw: raw.append(file)
            case .jpeg: jpeg.append(file)
            case .video: video.append(file)
            }
        }
        return ScanResult(raw: sorted(raw), jpeg: sorted(jpeg), video: sorted(video))
    }

    /// Spec 03 §4: ascending by capture timestamp, tie-broken by path string.
    static func sorted(_ files: [MediaFile]) -> [MediaFile] {
        files.sorted {
            if $0.captureDate != $1.captureDate { return $0.captureDate < $1.captureDate }
            return $0.url.path < $1.url.path
        }
    }

    struct Candidate: Sendable {
        let url: URL
        let kind: MediaKind
        let modified: Date
    }

    /// One recursive walk: skips `._*`, prunes `_rejected` at any depth, does not follow symlinks.
    static func walk(root: URL) -> [Candidate] {
        let fm = FileManager.default
        var results: [Candidate] = []
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else { return [] }

        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey])
            if values?.isDirectory == true {
                if url.lastPathComponent == MoveRejected.directoryName {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            guard let kind = MediaKind.of(url) else { continue }
            results.append(Candidate(url: url, kind: kind,
                                     modified: values?.contentModificationDate ?? Date(timeIntervalSince1970: 0)))
        }
        return results
    }

    // MARK: - Capture date

    static let exifFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        return formatter
    }()

    typealias CaptureInfo = (date: Date, exposure: Exposure?)

    /// Spec 03 §5: EXIF `DateTimeOriginal`, then birthtime, then mtime.
    static func captureDate(for url: URL, kind: MediaKind, cache: DateCache?) async -> Date {
        await captureInfo(for: url, kind: kind, cache: cache).date
    }

    /// The capture date plus, for stills, the EXIF exposure, read in the same pass.
    static func captureInfo(for url: URL, kind: MediaKind, cache: DateCache?) async -> CaptureInfo {
        if kind != .video {
            return await withCheckedContinuation { continuation in
                readQueue.async { continuation.resume(returning: stillInfo(for: url, cache: cache)) }
            }
        }
        let (attributes, modified) = attributes(of: url)
        let mtime = modified.timeIntervalSince1970
        if let cached = cache?.info(forPath: url.path, mtime: mtime) { return cached }
        let date = await videoCreationDate(url) ?? (attributes?[.creationDate] as? Date) ?? modified
        cache?.store(path: url.path, mtime: mtime, date: date, exposure: nil)
        return (date, nil)
    }

    private static func attributes(of url: URL) -> (all: [FileAttributeKey: Any]?, modified: Date) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = (attributes?[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
        return (attributes, modified)
    }

    private static func stillInfo(for url: URL, cache: DateCache?) -> CaptureInfo {
        let (attributes, modified) = attributes(of: url)
        let mtime = modified.timeIntervalSince1970
        if let cached = cache?.info(forPath: url.path, mtime: mtime) { return cached }
        let (exifDate, exposure) = exifInfo(url)
        let date = exifDate ?? (attributes?[.creationDate] as? Date) ?? modified
        cache?.store(path: url.path, mtime: mtime, date: date, exposure: exposure)
        return (date, exposure)
    }

    /// EXIF `DateTimeOriginal` via ImageIO, parsed in the local time zone. Spec 03 §5.
    static func exifDate(_ url: URL) -> Date? { exifInfo(url).date }

    /// From the file's header when that yields a date, otherwise through ImageIO.
    static func exifInfo(_ url: URL) -> (date: Date?, exposure: Exposure?) {
        if let header = CameraHeader.read(url), let text = header.dateText,
           let date = exifFormatter.date(from: text) { return (date, header.exposure) }
        return imageIOInfo(url)
    }

    static func imageIOInfo(_ url: URL) -> (date: Date?, exposure: Exposure?) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return (nil, nil) }

        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        var exposure: Exposure?
        if let time = exif?[kCGImagePropertyExifExposureTime] as? Double, time > 0 {
            exposure = Exposure(time: time, bias: exif?[kCGImagePropertyExifExposureBiasValue] as? Double ?? 0)
        }
        if let value = exif?[kCGImagePropertyExifDateTimeOriginal] as? String,
           let date = exifFormatter.date(from: value) { return (date, exposure) }
        if let value = exif?[kCGImagePropertyExifDateTimeDigitized] as? String,
           let date = exifFormatter.date(from: value) { return (date, exposure) }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let value = tiff[kCGImagePropertyTIFFDateTime] as? String,
           let date = exifFormatter.date(from: value) { return (date, exposure) }
        return (nil, exposure)
    }

    static func videoCreationDate(_ url: URL) async -> Date? {
        let asset = AVURLAsset(url: url)
        guard let item = try? await asset.load(.creationDate) else { return nil }
        return try? await item.load(.dateValue)
    }

    // MARK: - Subfolders

    /// Spec 03 §7: the first path component of the file's parent relative to the root, or the
    /// root's own basename when the file sits directly in the root, or the parent's basename
    /// when the file is not under the root at all.
    public static func subfolderName(for url: URL, root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let parent = url.standardizedFileURL.deletingLastPathComponent().path
        if parent == rootPath {
            return root.standardizedFileURL.lastPathComponent
        }
        guard parent.hasPrefix(rootPath + "/") else {
            return url.standardizedFileURL.deletingLastPathComponent().lastPathComponent
        }
        let relative = String(parent.dropFirst(rootPath.count + 1))
        return relative.split(separator: "/").first.map(String.init)
            ?? root.standardizedFileURL.lastPathComponent
    }

    /// `[(name, count)]` sorted by name. Spec 03 §7.
    public static func subfolderCounts(_ urls: [URL], root: URL) -> [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for url in urls { counts[subfolderName(for: url, root: root), default: 0] += 1 }
        return counts.sorted { $0.key < $1.key }.map { (name: $0.key, count: $0.value) }
    }
}
