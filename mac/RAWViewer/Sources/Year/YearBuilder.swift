import CoreGraphics
import Foundation
import ImageIO
import Observation

/// A folder of a year that can get previews: one shoot.
struct YearShoot: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let name: String
    /// The folder the shoot is in, `/Volumes/NAS/Photos/2026/Travel`.
    let group: String
    /// Photos whose preview is missing or shows an older edit.
    var todo: [YearPhoto] = []
    /// Photos that can't get one now: no Lightroom preview, and the drive is not connected.
    var offline = 0
}

/// Makes the stored previews of a year. Takes Lightroom's preview when there is a large one (it
/// shows the edit), else the one inside the original file.
@MainActor
@Observable
final class YearBuilder {
    /// Measured over a year: 1000 px HEIC plus 400 px JPEG.
    nonisolated static let bytesPerPhoto = 70_000

    let year: String
    private(set) var done = 0
    private(set) var total = 0
    private(set) var failed = 0
    @ObservationIgnored private var run: Run?
    @ObservationIgnored private var started = Date()

    /// `42 min`, once there is something to go by.
    var timeLeft: String? {
        let elapsed = Date().timeIntervalSince(started)
        guard done > 50, elapsed > 10, done < total else { return nil }
        let minutes = Int((elapsed / Double(done) * Double(total - done) / 60).rounded(.up))
        return minutes < 90 ? "\(minutes) min" : "\((minutes + 30) / 60) h"
    }

    init(year: String) { self.year = year }

    // MARK: - What to do

    /// Changes when the photo's edit does. `False` / `True` as in the first previews ever made.
    nonisolated static func version(_ photo: YearPhoto, _ entry: LightroomPreviews.Entry?) -> String {
        "\(photo.preview)-\(entry?.digest ?? "")-\(photo.edited ? "True" : "False")"
    }

    nonisolated static func plan(_ photos: [YearPhoto], stored: [Int: YearPreviews.Entry], lightroom: [Int: LightroomPreviews.Entry],
                                 isConnected: (String) -> Bool = YearBuilder.isConnected) -> [YearShoot] {
        var drives: [String: Bool] = [:]
        var shoots: [String: YearShoot] = [:]
        for (folder, photos) in Dictionary(grouping: photos, by: \.folder) {
            let drive = Self.drive(folder)
            let connected = drives[drive] ?? isConnected(drive)
            drives[drive] = connected
            let shoot = YearCatalog.shoot(folder)
            var known = shoots[shoot.path] ?? YearShoot(path: shoot.path, name: shoot.name, group: shoot.group)
            for photo in photos {
                let entry = lightroom[photo.preview]
                if let have = stored[photo.id] {
                    // Lightroom's previews may be deleted by now: what was made from them stays.
                    let newer = entry != nil && have.version != version(photo, entry)
                    let larger = have.source == .small && !photo.edited && connected
                    if newer || larger { known.todo.append(photo) }
                } else if entry != nil || connected {
                    known.todo.append(photo)
                } else {
                    known.offline += 1
                }
            }
            shoots[shoot.path] = known
        }
        return shoots.values.filter { !$0.todo.isEmpty || $0.offline > 0 }
            .sorted { ($0.group, $0.name) < ($1.group, $1.name) }
    }

    /// `/Volumes/NAS`, or `/` for the startup disk.
    nonisolated static func drive(_ folder: String) -> String {
        let parts = folder.split(separator: "/")
        return parts.first == "Volumes" && parts.count > 1 ? "/Volumes/\(parts[1])" : "/"
    }

    nonisolated static func isConnected(_ drive: String) -> Bool { FileManager.default.fileExists(atPath: drive) }

    // MARK: - Folders left out

    private nonisolated static let choicesKey = "yearFolderChoices"

    /// Folder → whether it gets previews.
    nonisolated static func choices() -> [String: Bool] {
        UserDefaults.standard.dictionary(forKey: choicesKey) as? [String: Bool] ?? [:]
    }

    /// A shoot follows its group unless it was chosen itself.
    nonisolated static func isChosen(shoot: String, group: String, choices: [String: Bool]) -> Bool {
         choices[shoot] ?? choices[group] ?? true
    }

    nonisolated static func choose(_ chosen: Bool, shoots: [String], group: String? = nil) {
        var choices = choices()
        for shoot in shoots { choices[shoot] = group == nil ? chosen : nil }
        if let group { choices[group] = chosen }
        UserDefaults.standard.set(choices, forKey: choicesKey)
    }

    // MARK: - Doing it

    /// Returns when all are made or `stop()` was called. Everything made so far stays.
    func build(_ photos: [YearPhoto], previews: YearPreviews, lightroom: LightroomPreviews) async {
        let run = Run(photos: photos, previews: previews, lightroom: lightroom)
        self.run = run
        (done, total, failed) = (0, photos.count, 0)
        started = Date()
        // Hours on a slow drive: keep the Mac awake and the app at full speed.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Making previews of \(year)")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let progress = Task { [weak self] in
            while !Task.isCancelled {
                self?.done = run.count
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        await run.finish()
        progress.cancel()
        done = run.count
        failed = run.failures
        self.run = nil
    }

    func stop() { run?.stop() }

    /// The work itself, on its own threads: reading from a network drive blocks.
    private final class Run: @unchecked Sendable {
        private static let threads = 8, saveEvery = 1000

        private let photos: [YearPhoto]
        private let previews: YearPreviews
        private let lightroom: LightroomPreviews
        private let lock = NSLock()
        private var position = 0
        private var entries: [Int: YearPreviews.Entry]
        private var finished = 0
        private var failedCount = 0
        private var stopped = false

        init(photos: [YearPhoto], previews: YearPreviews, lightroom: LightroomPreviews) {
            self.photos = photos
            self.previews = previews
            self.lightroom = lightroom
            entries = previews.entries()
        }

        var count: Int { lock.withLock { finished } }
        var failures: Int { lock.withLock { failedCount } }
        func stop() { lock.withLock { stopped = true } }

        func finish() async {
            await withCheckedContinuation { continuation in
                let group = DispatchGroup()
                let queue = DispatchQueue(label: "year-builder", qos: .utility, attributes: .concurrent)
                for _ in 0..<Self.threads { queue.async(group: group) { self.work() } }
                group.notify(queue: queue) {
                    try? self.previews.save(self.entries)
                    continuation.resume()
                }
            }
        }

        private func work() {
            while let photo = next() {
                let entry = autoreleasepool { make(photo) }
                lock.lock()
                if let entry { entries[photo.id] = entry } else { failedCount += 1 }
                finished += 1
                if finished % Self.saveEvery == 0 { try? previews.save(entries) }
                lock.unlock()
            }
        }

        private func next() -> YearPhoto? {
            lock.withLock {
                guard !stopped, position < photos.count else { return nil }
                defer { position += 1 }
                return photos[position]
            }
        }

        private func make(_ photo: YearPhoto) -> YearPreviews.Entry? {
            let known = lock.withLock { entries[photo.id] }
            let entry = lightroom.entries[photo.preview]
            let version = YearBuilder.version(photo, entry)
            guard let (image, source) = YearBuilder.image(photo, entry, lightroom) else { return nil }
            // Lightroom kept only a tiny one of this edit: a large one of the edit before is better.
            if source == .small, var known, known.source == .lightroom || known.source == .original {
                known.version = version
                return known
            }
            guard (try? previews.write(image, id: photo.id)) != nil else { return nil }
            let scale = min(1, Double(YearPreviews.largeEdge) / Double(max(image.width, image.height)))
            return .init(version: version, width: max(1, Int((Double(image.width) * scale).rounded())),
                         height: max(1, Int((Double(image.height) * scale).rounded())),
                         source: source == .small && YearBuilder.isConnected(YearBuilder.drive(photo.folder)) ? .tiny : source)
        }
    }

    nonisolated static func image(_ photo: YearPhoto, _ entry: LightroomPreviews.Entry?,
                                  _ lightroom: LightroomPreviews) -> (CGImage, YearPreviews.Entry.Source)? {
        let edge = YearPreviews.largeEdge
        let small = entry.flatMap { lightroom.image($0, edge: edge) }
        if let small, Double(max(small.width, small.height)) >= Double(edge) * 0.9 { return (small, .lightroom) }
        // The original doesn't show an edit, so for an edited photo even a tiny preview is better.
        if !photo.edited || small == nil {
            let file = URL(fileURLWithPath: photo.folder + photo.name)
            if FileManager.default.fileExists(atPath: file.path),
               let image = fuji(file, edge: edge) ?? PreviewDecoder().thumbnail(url: file, kind: MediaKind.of(file) ?? .jpeg, maxPixelSize: edge) {
                return (image, .original)
            }
        }
        return small.map { ($0, .small) }
    }

    /// The camera's JPEG inside a RAF, read in one go: a third faster over the network than ImageIO.
    private nonisolated static func fuji(_ file: URL, edge: Int) -> CGImage? {
        guard file.pathExtension.lowercased() == "raf", let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 92), head.count == 92, head.starts(with: Array("FUJIFILM".utf8)) else { return nil }
        func number(_ at: Int) -> Int { head[at..<at + 4].reduce(0) { $0 << 8 | Int($1) } }
        let length = number(88)
        guard length > 0, length < 100_000_000, (try? handle.seek(toOffset: UInt64(number(84)))) != nil,
              let data = try? handle.read(upToCount: length), let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                               kCGImageSourceCreateThumbnailWithTransform: true,
                                                               kCGImageSourceThumbnailMaxPixelSize: edge,
                                                               kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
