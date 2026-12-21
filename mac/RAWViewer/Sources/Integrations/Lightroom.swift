import AppKit
import Foundation

public enum Lightroom {

    public static let bundleIdentifier = "com.adobe.LightroomClassicCC7"

    /// Candidate application bundles, checked when the bundle identifier lookup
    /// fails. More locations can simply be appended.
    public static let applicationCandidates: [String] = [
        "/Applications/Adobe Lightroom Classic/Adobe Lightroom Classic.app",
        "/Applications/Adobe Lightroom Classic.app"
    ]

    /// Location of Lightroom Classic, or `nil` when it is not installed.
    public static var applicationURL: URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return url
        }
        let fm = FileManager.default
        if let path = applicationCandidates.first(where: { fm.fileExists(atPath: $0) }) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return nil
    }

    /// Opens every file in Lightroom Classic.
    /// Returns `false` when Lightroom is not installed, so the caller can show
    /// the "Adobe Lightroom Classic not found" snackbar.
    @discardableResult
    public static func open(files: [URL]) -> Bool {
        guard let app = applicationURL else { return false }
        guard !files.isEmpty else { return true }
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(files, withApplicationAt: app, configuration: configuration)
        return true
    }

    public enum ImportResult: Equatable, Sendable {
        case sent, notInstalled, stillRunning, catalogDidNotOpen
    }

    public static var runningApplication: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first
    }

    /// Imports `files` into `catalog`. Lightroom imports into the catalog it has open, so with
    /// another one open it quits first (its own quit, backup prompt included) and starts again
    /// with `catalog`. `onStatus` reports each wait; `afterQuit` runs once Lightroom is gone.
    @MainActor
    public static func open(files: [URL], in catalog: URL,
                            onStatus: (String) -> Void,
                            afterQuit: () async -> Void = {}) async -> ImportResult {
        guard let app = applicationURL else { return .notInstalled }
        let name = LightroomCatalog.name(catalog)
        if let running = runningApplication {
            if LightroomCatalog.isOpen(catalog) {
                open(files: files)
                return .sent
            }
            onStatus("Quitting Lightroom to open \(name)…")
            running.terminate()
            guard await waitUntil(seconds: 300, { running.isTerminated }) else { return .stillRunning }
            await afterQuit()
        }
        onStatus("Opening \(name) in Lightroom…")
        _ = try? await NSWorkspace.shared.open([catalog], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        guard await waitUntil(seconds: 180, { runningApplication != nil && LightroomCatalog.isOpen(catalog) }) else {
            return .catalogDidNotOpen
        }
        open(files: files)
        return .sent
    }

    @MainActor
    private static func waitUntil(seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return true
    }
}
