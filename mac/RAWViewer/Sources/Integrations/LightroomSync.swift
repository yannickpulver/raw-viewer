import AppKit

/// Keeps the Lightroom collection "raw-viewer" in step with the `P` marks: runs
/// `LightroomCatalog.sync` on launch, after every mark, and when Lightroom quits. One sync at a
/// time, off the main thread. While Lightroom has the catalog open nothing is written; the
/// next sync after Lightroom quits catches up.
@MainActor
public final class LightroomSync {
    public enum Trigger: Sendable { case launch, mark, lightroomQuit }

    private let marks: LightroomMarks
    private let catalog: @Sendable () -> URL?
    private var chain: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    /// Snackbar text: changes made, a failure, or (after a mark) that it has to wait.
    public var onMessage: ((String) -> Void)?

    public init(marks: LightroomMarks, catalog: @escaping @Sendable () -> URL?) {
        self.marks = marks
        self.catalog = catalog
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
        let catalog = catalog
        chain = Task { [weak self] in
            await previous?.value
            if trigger == .lightroomQuit {
                // Lightroom drops its lock file just before the process ends; give it a moment.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            let message = await Task.detached(priority: .utility) {
                Self.run(trigger, marks: marks, catalog: catalog())
            }.value
            if let message { self?.onMessage?(message) }
        }
    }

    /// Waits for every sync started so far. For tests.
    public func waitForIdle() async { await chain?.value }

    nonisolated static func run(_ trigger: Trigger, marks: LightroomMarks, catalog: URL?) -> String? {
        let collection = "\u{201C}\(LightroomMarks.collectionName)\u{201D}"
        guard let catalog else {
            return trigger == .mark ? "Lightroom catalog not found" : nil
        }
        var synced = marks.loadSynced()
        do {
            let result = try LightroomCatalog.sync(catalog: catalog, collection: LightroomMarks.collectionName,
                                                   marks: marks.all, synced: &synced)
            marks.saveSynced(synced)
            var parts: [String] = []
            if result.added > 0 { parts.append("\(result.added) added") }
            if result.removed > 0 { parts.append("\(result.removed) removed") }
            if !parts.isEmpty { return "Lightroom \(collection): \(parts.joined(separator: ", "))" }
            if trigger == .mark, result.pending > 0 { return "Marked \u{00B7} goes into \(collection) once imported" }
            return nil
        } catch LightroomCatalog.Failure.lightroomOpen {
            return trigger == .mark ? "Marked \u{00B7} goes into \(collection) when Lightroom quits" : nil
        } catch {
            return "Lightroom sync failed: \(error)"
        }
    }
}
