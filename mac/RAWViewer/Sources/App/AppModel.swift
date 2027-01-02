import AppKit
import Observation
import Sparkle
import SwiftUI
import UniformTypeIdentifiers

/// UI-side state and every user action. Both the menu bar and the key dispatcher call in here,
/// so the two can never drift apart.
@MainActor
@Observable
public final class AppModel {

    public static let shared = AppModel()

    public let library: Library
    public let remote: RemoteRating
    let video = VideoController()

    /// Checks the appcast at launch and every 24h, and shows Sparkle's own dialog. Local builds
    /// carry `CFBundleVersion` 1, so the scheduled check stays off in Debug.
    @ObservationIgnored
    private let updater = SPUStandardUpdaterController(
        startingUpdater: !AppModel.isDebug, updaterDelegate: nil, userDriverDelegate: nil)

    #if DEBUG
    private static let isDebug = true
    #else
    private static let isDebug = false
    #endif

    var showHelp = false
    var showStats = false
    /// Bumped to ask the focused canvas to rotate / toggle 2x. Spec 01 §15-16.
    var rotationToken = 0
    var compareRotationToken = 0
    var zoomToken = 0
    /// Bumped to ask the canvas to zoom onto `faceFocus`.
    var faceFocusToken = 0
    var faceFocus: CGRect?
    var statsTick = 0

    /// The app uses `shared`; tests pass a `Library` with temporary stores.
    init(library: Library? = nil) {
        // Never touch the real Lightroom catalog while the app only hosts the unit tests.
        let hostsTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let resolved: Library
        if let library {
            resolved = library
        } else if hostsTests || AppPaths.isolatedSupportDirectory != nil {
            resolved = Library()
        } else {
            resolved = Library(lightroomCatalogs: { LightroomCatalog.knownCatalogURLs() })
        }
        self.library = resolved
        self.remote = RemoteRating(library: resolved)
    }

    var filesLoaded: Bool { !library.files.isEmpty }
    /// The current file is a video: in MOV mode, or a clip inside ALL.
    var showsVideo: Bool { library.currentFile?.kind == .video }
    var isGrid: Bool { library.displayMode == .grid }

    // MARK: - Year

    /// The year on screen, instead of a folder.
    private(set) var year: YearModel?
    /// The years in Lightroom's catalogs, for the launch screen.
    private(set) var years: [YearCatalog.Year] = []
    /// The tiles of the years with previews, by year.
    private(set) var yearCovers: [String: YearCover] = [:]
    /// Previews being made. Goes on when the year is closed.
    private(set) var yearBuilder: YearBuilder?

    /// Each catalog on its own: one in a protected folder waits for the macOS permission dialog,
    /// and the others must not wait with it.
    func findYears() async {
        await withTaskGroup(of: [YearCatalog.Year].self) { group in
            for catalog in LightroomCatalog.knownCatalogURLs() {
                group.addTask(priority: .userInitiated) { YearCatalog.years(in: [catalog]) }
            }
            var found: [YearCatalog.Year] = []
            for await years in group {
                found += years
                self.years = YearCatalog.largest(found)
            }
        }
        for name in YearPreviews.years() {
            let year = years.first { $0.name == name }, known = yearCovers[name]
            let cover = await Task.detached(priority: .userInitiated) { YearCover.load(name, year: year, known: known) }.value
            if let cover { yearCovers[name] = cover }
        }
    }

    func openYear(_ name: String) {
        library.closeFolder()
        let year = YearModel(year: name) { [weak self] saved, marked in
            guard let self else { return }
            let collection = "\u{201C}\(LightroomMarks.collectionName)\u{201D}"
            self.library.post(SnackbarEvent(text: saved ? "\(marked ? "Marked" : "Unmarked") for Lightroom \(collection)"
                                                        : "Failed to save the Lightroom mark", durationMs: saved ? 1500 : 4000))
            if saved { self.library.lightroomSync?.sync(.mark) }
        }
        self.year = year
        Task {
            await year.load(catalog: years.first { $0.name == name }?.catalog
                            ?? LightroomCatalog.suggested(forYear: Int(name) ?? 0, in: LightroomCatalog.knownCatalogURLs()))
        }
    }

    func closeYear() { year = nil }

    func createPreviews(of name: String, photos: [YearPhoto], lightroom: LightroomPreviews) {
        guard yearBuilder == nil, !photos.isEmpty else { return }
        let builder = YearBuilder(year: name)
        yearBuilder = builder
        Task {
            // A year that starts empty fills up while it is made.
            let refresh = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(20))
                    if !Task.isCancelled, let year, year.year == name, !year.isLarge { await year.reload(replaced: false) }
                }
            }
            await builder.build(photos, previews: YearPreviews(year: name), lightroom: lightroom)
            refresh.cancel()
            yearBuilder = nil
            if let year, year.year == name { await year.reload(replaced: true) }
            let failed = builder.failed == 0 ? "" : ", \(builder.failed.formatted()) photos not found"
            library.post(SnackbarEvent(text: "\((builder.done - builder.failed).formatted()) previews of \(name) created\(failed)", durationMs: 4000))
        }
    }

    // MARK: - Folder opening

    func openFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = library.recentFolders.first(where: RecentFolders.isReachable)
            ?? FileManager.default.homeDirectoryForCurrentUser
        guard panel.runModal() == .OK, let url = panel.url else { return }
        library.openFolder(url)
    }

    /// Only directories are accepted; the first one wins. Spec 02 §6.
    @discardableResult
    func openFirstDirectory(in urls: [URL]) -> Bool {
        var isDirectory: ObjCBool = false
        for url in urls where FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue {
                library.openFolder(url)
                return true
            }
        }
        return false
    }

    // MARK: - Actions

    func rotate() {
        guard filesLoaded, !showsVideo else { return }
        if library.isCompareActive, library.focusedPane == .left {
            compareRotationToken += 1
        } else {
            rotationToken += 1
        }
    }

    func focusFace(_ rect: CGRect) {
        faceFocus = rect
        faceFocusToken += 1
    }

    /// Spec 02 §1: `Space` is play/pause on a video, 2x zoom otherwise.
    func toggleSpace() {
        if showsVideo, !library.isCompareActive, library.displayMode != .duel { video.togglePlay() } else { zoomToken += 1 }
    }

    /// Spec 02 §1-2, plus the mac app's overlays and multi-selection: help → stats →
    /// multi-selection → grid → duel → compare → close the folder.
    /// One level up per press: overlay, multi-selection, duel or compare, then the single
    /// view goes to the grid and the grid back to the start screen. Mac app change: the single
    /// view used to close the folder and the grid to return to the single view.
    func escape() {
        if showHelp { showHelp = false; return }
        if showStats { showStats = false; return }
        if let year {
            if year.isLarge { year.closeLarge() } else { closeYear() }
            return
        }
        if library.closeQuickPreview() { return }
        if library.clearMultiSelection() { return }
        if library.displayMode == .duel { library.toggleDuel(); return }
        if library.isCompareActive { library.exitCompare(); return }
        if library.displayMode == .single, !library.files.isEmpty { library.showGrid(true); return }
        library.closeFolder()
    }

    func moveRejected() {
        Task {
            guard let prompt = await library.moveRejected() else { return }
            let alert = NSAlert()
            alert.messageText = prompt
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Yes")
            alert.addButton(withTitle: "No")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            await library.performMoveRejected()
        }
    }

    /// Mac app addition, mirroring `moveRejected()`. Prompts for a destination folder, then
    /// confirms before moving every file of the current filtered timeline into it.
    func moveShownFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Move Here"
        panel.directoryURL = library.currentFile?.url.deletingLastPathComponent() ?? library.folder
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        Task {
            guard let prompt = await library.moveShownPrompt(to: destination) else { return }
            let alert = NSAlert()
            alert.messageText = prompt
            alert.informativeText = "XMP sidecars move with their files. This can't be undone in the app."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Yes")
            alert.addButton(withTitle: "No")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            await library.performMoveShown(to: destination)
        }
    }

    /// `Cmd+L`: asks which catalog to import into, the one for the photos' year preselected.
    /// Spec 01 §22.
    func openInLightroom() {
        guard let request = library.lightroomImport() else { return }
        guard !request.catalogs.isEmpty else {
            Task { await library.openInLightroom(request, catalog: nil) }
            return
        }
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26), pullsDown: false)
        for catalog in request.catalogs {
            let name = LightroomCatalog.name(catalog)
            popup.addItem(withTitle: LightroomCatalog.isOpen(catalog) ? "\(name) (open)" : name)
        }
        if let suggested = request.suggested, let index = request.catalogs.firstIndex(of: suggested) {
            popup.selectItem(at: index)
        }
        let alert = NSAlert()
        alert.messageText = "Import \(request.files.count) files into Lightroom"
        alert.informativeText = "If Lightroom has another catalog open, it quits and opens this one."
        alert.accessoryView = popup
        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let catalog = request.catalogs[popup.indexOfSelectedItem]
        Task { await library.openInLightroom(request, catalog: catalog) }
    }

    func quit() {
        NSApp.terminate(nil)
    }

    func checkForUpdates() {
        updater.checkForUpdates(nil)
    }

    // MARK: - Key dispatch (spec 02 §1-2)

    enum KeyCode {
        static let left: UInt16 = 123
        static let right: UInt16 = 124
        static let down: UInt16 = 125
        static let up: UInt16 = 126
        static let ret: UInt16 = 36
        static let enter: UInt16 = 76
        static let escape: UInt16 = 53
        static let space: UInt16 = 49
        static let backspace: UInt16 = 51
        static let pageUp: UInt16 = 116
        static let pageDown: UInt16 = 121
        /// Top-row `0`-`5` on the physical keyboard, so non-US layouts rate correctly.
        static let digits: [UInt16: Int] = [29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5]
    }

    /// Physical key first (layout-independent), then the produced character as a fallback
    /// (numeric keypad, layouts that move the digit row).
    private func digit(keyCode: UInt16, characters: String) -> Int? {
        if let value = KeyCode.digits[keyCode] { return value }
        if let value = Int(characters), (0...5).contains(value) { return value }
        return nil
    }

    /// Returns `true` when the event was consumed.
    func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        // Spec 02 §0: Cmd and Ctrl are interchangeable, and the match is exact equality.
        let command = modifiers == .command || modifiers == .control
        let bare = modifiers.isEmpty
        let shift = modifiers == .shift
        let key = event.keyCode
        let characters = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // Escape's overlay / multi-selection / grid / compare / folder ladder runs before the
        // grid-mode refusal below, which would otherwise swallow it via KeyCode.escape.
        if key == KeyCode.escape { escape(); return true }
        if let year, year.handleKey(keyCode: key, characters: characters, bare: bare) { return true }

        // Mac app addition: in the duel the arrows choose and ⌘Z undoes. Rating keys and X
        // rest, so a stray key cannot rate a frame behind the duel's back.
        if library.displayMode == .duel {
            switch key {
            case KeyCode.left: library.decideDuel(.left); return true
            case KeyCode.right: library.decideDuel(.right); return true
            case KeyCode.down: library.decideDuel(.both); return true
            case KeyCode.up: return true
            default: break
            }
            if command, characters == "z" { library.undoDuel(); return true }
            if bare, characters == "x" || digit(keyCode: key, characters: characters) != nil { return true }
        }

        // Mac app addition: days, in the grid and the single view alike.
        if modifiers == .option, key == KeyCode.down || key == KeyCode.up {
            library.navigateDay(by: key == KeyCode.down ? 1 : -1)
            return true
        }
        if key == KeyCode.pageDown || key == KeyCode.pageUp {
            library.navigateDay(by: key == KeyCode.pageDown ? 1 : -1)
            return true
        }

        // Grid mode gets first refusal.
        if isGrid {
            switch key {
            case KeyCode.right: library.gridMove(dx: 1, dy: 0); return true
            case KeyCode.left: library.gridMove(dx: -1, dy: 0); return true
            case KeyCode.down: library.gridMove(dx: 0, dy: 1); return true
            case KeyCode.up: library.gridMove(dx: 0, dy: -1); return true
            case KeyCode.ret, KeyCode.enter: library.toggleGrid(); return true
            case KeyCode.space where bare: library.toggleQuickPreview(); return true
            default: break
            }
            if characters == "c", bare { return true }
            if characters == "s", command { return true }
        }

        // Command-modified bindings first, so `O` / `S` / digits keep their bare meaning.
        if command {
            switch characters {
            case "o": openFolderPanel(); return true
            case "l": guard filesLoaded else { return true }; openInLightroom(); return true
            case "d": Task { await library.exportToResolve() }; return true
            case "s": guard filesLoaded else { return true }; library.toggleFilmstrip(); return true
            case "a": guard filesLoaded else { return true }; library.selectAll(); return true
            case "q", "w": quit(); return true
            default: break
            }
            if key == KeyCode.backspace { moveRejected(); return true }
            if let value = digit(keyCode: key, characters: characters) {
                Task { await library.setRatingFilter(value) }
                return true
            }
        }

        if shift, characters == "r" {
            guard filesLoaded else { return true }
            Task { await library.jumpToLastRated() }
            return true
        }
        // Mac app addition: no Python-app equivalent.
        if shift, characters == "s" {
            library.toggleScenes()
            return true
        }

        if bare {
            if let value = digit(keyCode: key, characters: characters) {
                library.rate(value)
                return true
            }
            switch characters {
            case "x": if filesLoaded { library.toggleReject() }; return true
            case "s": if filesLoaded { library.jumpToFirst() }; return true
            case "r": rotate(); return true
            case "c": library.toggleCompare(); return true
            case "g": library.toggleGrid(); return true
            case "f": library.toggleFaces(); return true
            // Mac app addition: no Python-app equivalent.
            case "v": library.toggleDuel(); return true
            case "u": library.toggleUnviewed(); return true
            case "k": if filesLoaded { library.toggleStack() }; return true
            case "p": if filesLoaded { library.toggleLightroomMark() }; return true
            default: break
            }
        }

        // Bindings that deliberately ignore modifiers. Spec 02 §1.
        switch key {
        case KeyCode.right: library.navigate(by: 1); return true
        case KeyCode.left: library.navigate(by: -1); return true
        // Mac app addition: frames go left / right, scenes up / down.
        case KeyCode.down: library.navigateScene(by: 1); return true
        case KeyCode.up: library.navigateScene(by: -1); return true
        case KeyCode.space: toggleSpace(); return true
        default: break
        }
        // Deviation from spec 02 (H / M ignore modifiers): on macOS `Cmd+H` hides the app,
        // `Cmd+M` minimises and `Cmd+,` opens preferences. Those belong to the system.
        if modifiers.contains(.command), ["h", "m", ","].contains(characters) { return false }

        switch characters {
        case "i": library.toggleSidebar(); return true
        case "e": if filesLoaded { library.jumpToLast() }; return true
        case "o": if filesLoaded { library.revealInFinder() }; return true
        case "j": library.switchViewMode(.jpeg, toggle: true); return true
        case "m": library.switchViewMode(.video, toggle: true); return true
        case "a": library.switchViewMode(.all, toggle: true); return true
        case "h": showHelp.toggle(); return true
        case "t": showStats.toggle(); return true
        default: return false
        }
    }
}
