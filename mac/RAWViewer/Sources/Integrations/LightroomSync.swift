import AppKit

/// Keeps the Lightroom collection "raw-viewer" in step with the `P` marks: runs
/// `LightroomCatalog.sync` for every known catalog on launch, after every mark, and when
/// Lightroom quits. One sync at a time, off the main thread. The catalog Lightroom has open is
/// skipped; the next sync after Lightroom quits catches up. A mark whose photo is in no
/// catalog yet stays pending and is looked for again on every sync.
@MainActor
public final class LightroomSync {
    public enum Trigger: Sendable { case launch, mark, lightroomQuit }

    private let marks: LightroomMarks
    private let catalogs: @Sendable () -> [URL]
    private var chain: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    /// Snackbar text: changes made, a failure, or (after a mark) that it has to wait.
    public var onMessage: ((String) -> Void)?

    public init(marks: LightroomMarks, catalogs: @escaping @Sendable () -> [URL]) {
        self.marks = marks
        self.catalogs = catalogs
    }

    /// Watches for Lightroom quitting and syncs once now.
    public func start() {
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == LightroomCatalog.lightroomBundleIdentifier else { return }
            MainActor.assumeIsolated { self?.sync(.lightroomQuit) }
        }
        sync(.launch)
    }

    public func sync(_ trigger: Trigger) {
        let previous = chain
        let marks = marks
        let catalogs = catalogs
        chain = Task { [weak self] in
            await previous?.value
            if trigger == .lightroomQuit {
                // Lightroom drops its lock file just before the process ends; give it a moment.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            let message = await Task.detached(priority: .utility) {
                Self.run(trigger, marks: marks, catalogs: catalogs())
            }.value
            if let message { self?.onMessage?(message) }
        }
    }

    /// Waits for every sync started so far. For tests.
    public func waitForIdle() async { await chain?.value }

    nonisolated static func run(_ trigger: Trigger, marks: LightroomMarks, catalogs: [URL]) -> String? {
        let collection = "\u{201C}\(LightroomMarks.collectionName)\u{201D}"
        guard !catalogs.isEmpty else {
            return trigger == .mark ? "Lightroom catalog not found" : nil
        }
        let all = marks.all
        var synced = marks.loadSynced()
        var total = LightroomCatalog.Result()
        var skippedOpen = false
        var failures: [String] = []
        for catalog in catalogs {
            var entries = synced[catalog.path] ?? [:]
            do {
                let result = try LightroomCatalog.sync(catalog: catalog, collection: LightroomMarks.collectionName,
                                                       marks: all, synced: &entries)
                total.added += result.added
                total.removed += result.removed
            } catch LightroomCatalog.Failure.lightroomOpen {
                skippedOpen = true
            } catch {
                failures.append("\(catalog.deletingPathExtension().lastPathComponent): \(error)")
            }
            synced[catalog.path] = entries.isEmpty ? nil : entries
        }
        marks.saveSynced(synced)

        if !failures.isEmpty { return "Lightroom sync failed: \(failures.joined(separator: "; "))" }
        var parts: [String] = []
        if total.added > 0 { parts.append("\(total.added) added") }
        if total.removed > 0 { parts.append("\(total.removed) removed") }
        if !parts.isEmpty { return "Lightroom \(collection): \(parts.joined(separator: ", "))" }
        let placed = Set(synced.values.flatMap(\.keys))
        guard trigger == .mark, all.contains(where: { !placed.contains($0.key) }) else { return nil }
        return skippedOpen ? "Marked \u{00B7} goes into \(collection) when Lightroom quits"
                           : "Marked \u{00B7} goes into \(collection) once imported"
    }
}
