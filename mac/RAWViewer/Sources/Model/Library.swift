import AppKit
import Foundation
import Observation

/// A transient message for the bottom-centre snackbar. Spec 01 §4.
public struct SnackbarEvent: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let text: String
    public let durationMs: Int

    public init(text: String, durationMs: Int = 2000) {
        self.text = text
        self.durationMs = durationMs
    }
}

/// The single source of truth the UI binds to.
@MainActor
@Observable
public final class Library {

    // MARK: - State

    public private(set) var folder: URL?
    public private(set) var viewMode: ViewMode = .raw
    public private(set) var displayMode: DisplayMode = .single {
        didSet { if displayMode != .grid { quickPreview = false } }
    }
    /// `Space` in the grid: the current file large above the grid. Mac app addition.
    public private(set) var quickPreview = false
    public private(set) var modeStates = Library.emptyModeStates
    /// Shared across all modes and keyed by URL (deliberate deviation from spec 03 §9,
    /// where ratings were keyed by index into the per-mode unfiltered list).
    public private(set) var ratings: [URL: Int] = [:]
    /// Bumped on every ratings mutation so views that draw rating badges repaint even when
    /// neither the selection nor `ratings.count` changes (re-rating the same file).
    public private(set) var ratingsRevision: Int = 0
    /// Bumped on every multi-selection mutation. Like `ratingsRevision`, a closure stored in a
    /// view model struct is invisible to change detection, so grid/filmstrip repaint on this.
    public private(set) var selectionRevision: Int = 0
    /// Files of the open folder marked with `P` for the Lightroom collection "raw-viewer".
    /// Repaints ride on `ratingsRevision`, like the rating badges.
    public private(set) var lightroomMarked: Set<URL> = []

    public private(set) var pinnedFile: MediaFile?
    public var focusedPane: ComparePane = .right
    /// `I`: the right sidebar with the photo info, the filters and the faces.
    public var showSidebar: Bool { didSet { preferences.showSidebar = showSidebar } }
    public var filmstripVisible: Bool { didSet { preferences.filmstripVisible = filmstripVisible } }
    public private(set) var sortOrder: SortOrder { didSet { preferences.sortOrder = sortOrder } }
    /// Set on the dashboard, for every folder: while on, `faceIndex` sweeps each folder opened.
    public var faceDetection: Bool {
        didSet {
            preferences.faceDetection = faceDetection
            // Turning detection on should show something right away.
            if faceDetection { showFaces = true }
            refreshFaceIndex()
            // Without detection there are no scores to sort by.
            if !faceDetection, sortOrder == .bestFaces { setSortOrder(.oldestFirst) }
        }
    }
    /// `F`: face boxes on the canvas plus the face crops. Display only; detection keeps running.
    public var showFaces: Bool { didSet { preferences.showFaces = showFaces } }
    /// `⇧S`: cut every timeline into scenes. Mac app addition, no Python-app equivalent.
    public private(set) var groupScenes: Bool { didSet { preferences.groupScenes = groupScenes } }
    /// `U`: only the files no past session showed large. Mac app addition, not persisted.
    public private(set) var unviewedOnly = false

    public private(set) var isScanning = false
    public private(set) var scanProgressText: String?
    /// The second half of a slow scan: the folder is open and usable, in the order of the file
    /// dates, while the capture dates are still being read.
    public private(set) var isReadingDates = false
    public private(set) var snackbar: SnackbarEvent?
    public var resolveStatus: String?
    /// Guard for spec 06 §6: a second export is refused while one runs.
    public private(set) var isExportingToResolve = false

    /// Column count of the grid, set by the UI on layout so `gridMove` can use `GridLayout`.
    public var gridColumns: Int = 1
    /// Drawn cell edge in device pixels, set by the UI on layout: picks the thumbnail tier.
    public var gridCellPixels: Int = PreviewDecoder.gridThumbnailSize
    /// Smallest cell edge of the grid in points, from the sidebar's size slider. Persisted.
    public private(set) var gridCellSize: Int { didSet { preferences.gridCellSize = gridCellSize } }
    public static let gridCellSizeRange = 100...400

    public func setGridCellSize(_ size: Int) {
        let clamped = Self.clampGridCellSize(size)
        if clamped != gridCellSize { gridCellSize = clamped }
    }

    static func clampGridCellSize(_ size: Int) -> Int {
        min(gridCellSizeRange.upperBound, max(gridCellSizeRange.lowerBound, size))
    }

    public let scheduler: PreloadScheduler
    public let faceIndex: FaceIndex

    // MARK: - Dependencies

    private let scanner: FolderScanner
    private let ratingWriter = RatingWriter()
    private let recents: RecentFolders
    private let preferences: Preferences
    private let summaryStore: FolderSummaryStore
    private let picks: FolderPicks
    private let viewedStore: ViewedStore
    private let lightroomMarks: LightroomMarks
    /// `nil` when constructed without a catalog lookup (tests): marks are kept, never written.
    public let lightroomSync: LightroomSync?
    private let lightroomCatalogs: (@Sendable () -> [URL])?

    private var scanTask: Task<Void, Never>?
    /// Bumped on every `openFolder` / `closeFolder`; a scan task only mutates state while its
    /// own generation is still current, so a superseded scan can never write back.
    private var scanGeneration = 0
    /// The file a folder opened on by default (not resumed) while its order was provisional.
    @ObservationIgnored private var provisionalStart: URL?
    /// What the grid shows, to load again when the final order moves other files there.
    @ObservationIgnored private var lastGridRange: Range<Int>?
    private var writeChain: Task<Void, Never>?
    private var ratingsFullyLoaded = false
    private var pendingMoveSet: [URL] = []
    private var pendingMoveShownSet: [URL] = []

    /// Read from `body` on the empty state, so it must not participate in observation.
    @ObservationIgnored private var summaryCache: [String: FolderSummary]?
    @ObservationIgnored private var summarySaveTask: Task<Void, Never>?

    // MARK: - Viewed files (mac app addition)

    /// The folder `viewedBefore` and `viewedNow` belong to. Not `folder`, which already points
    /// at the next folder while it scans.
    @ObservationIgnored private var viewedFolder: URL?
    /// `ViewedStore.key`s shown large by past sessions, frozen at folder open. The `U` filter
    /// hides these, so a file viewed in this session stays in the filtered list.
    @ObservationIgnored private var viewedBefore: Set<String> = []
    /// Shown large in this session; written back together with `viewedBefore`.
    @ObservationIgnored private var viewedNow: Set<String> = []
    @ObservationIgnored private var viewedSaveTask: Task<Void, Never>?
    /// What is on disk for `viewedFolder`, so an unchanged position is not written again.
    @ObservationIgnored private var savedViewedEntry: ViewedStore.Entry?

    // MARK: - Shoot timer (spec 05 §11)

    private var shootPersistedElapsed: Double = 0
    private var shootSessionStart: Date?
    private var shootRatedCount: Int = 0
    private var shootLastRatingElapsed: Double?

    /// The whole shoot timer as one value, so `openFolder` can put it back when the scan of the
    /// new folder turns out to be empty (spec 01 §10: nothing changes).
    struct ShootTimerState {
        var persistedElapsed: Double
        var sessionStart: Date?
        var ratedCount: Int
        var lastRatingElapsed: Double?
    }

    var shootTimerState: ShootTimerState {
        get {
            ShootTimerState(persistedElapsed: shootPersistedElapsed,
                            sessionStart: shootSessionStart,
                            ratedCount: shootRatedCount,
                            lastRatingElapsed: shootLastRatingElapsed)
        }
        set {
            shootPersistedElapsed = newValue.persistedElapsed
            shootSessionStart = newValue.sessionStart
            shootRatedCount = newValue.ratedCount
            shootLastRatingElapsed = newValue.lastRatingElapsed
        }
    }

    public init(preferences: Preferences = .shared,
                recents: RecentFolders = .shared,
                scheduler: PreloadScheduler? = nil,
                summaryStore: FolderSummaryStore = .shared,
                picks: FolderPicks = .shared,
                viewedStore: ViewedStore = .shared,
                faceIndex: FaceIndex? = nil,
                lightroomMarks: LightroomMarks = .shared,
                scanner: FolderScanner = FolderScanner(),
                lightroomCatalogs: (@Sendable () -> [URL])? = nil) {
        self.preferences = preferences
        self.scanner = scanner
        self.recents = recents
        self.summaryStore = summaryStore
        self.picks = picks
        self.viewedStore = viewedStore
        self.lightroomMarks = lightroomMarks
        self.lightroomCatalogs = lightroomCatalogs
        self.lightroomSync = lightroomCatalogs.map { LightroomSync(marks: lightroomMarks, catalogs: $0) }
        self.scheduler = scheduler ?? PreloadScheduler()
        self.faceIndex = faceIndex ?? FaceIndex()
        self.showSidebar = preferences.showSidebar
        self.filmstripVisible = preferences.filmstripVisible
        self.sortOrder = preferences.sortOrder
        self.showFaces = preferences.showFaces
        self.faceDetection = preferences.faceDetection
        self.groupScenes = preferences.groupScenes
        self.gridCellSize = Self.clampGridCellSize(preferences.gridCellSize)
        recents.importLegacyIfNeeded(preferences: preferences)
        self.scheduler.onRatingDiscovered = { [weak self] url, rating in
            guard let self, self.ratings[url] == nil else { return }
            self.ratings[url] = rating
            self.ratingsRevision &+= 1
        }
        self.faceIndex.onSweepFinished = { [weak self] in self?.resortByFaces() }
        lightroomSync?.onMessage = { [weak self] text in
            self?.post(SnackbarEvent(text: text, durationMs: text.hasPrefix("Lightroom sync failed") ? 6000 : 2500))
        }
        lightroomSync?.start()
    }

    // MARK: - Derived accessors

    private static var emptyModeStates: [ViewMode: ModeState] {
        Dictionary(uniqueKeysWithValues: ViewMode.allCases.map { ($0, ModeState()) })
    }

    public var state: ModeState {
        get { modeStates[viewMode] ?? ModeState() }
        set { modeStates[viewMode] = newValue }
    }

    public var files: [MediaFile] { state.files }
    public var allFiles: [MediaFile] { state.allFiles }
    public var index: Int { state.index }
    public var currentFile: MediaFile? { state.currentFile }
    public var ratingFilter: RatingFilter { state.ratingFilter }
    public var folderFilter: String? { state.folderFilter }
    public var excludedFolders: Set<String> { state.excludedFolders }
    /// The current timeline's scenes, or `nil` while grouping is off or does not apply.
    public var scenes: Scenes? { state.scenes }
    /// The current timeline's days, or `nil` under Best Faces.
    public var days: Scenes? { state.days }
    public var isEmpty: Bool { files.isEmpty }
    /// True while a folder with at least one file in any mode is open, even if the active filter hides everything.
    public var hasLoadedFolder: Bool { modeStates.values.contains { !$0.allFiles.isEmpty } }
    public var isCompareActive: Bool { pinnedFile != nil }
    public var recentFolders: [URL] { recents.load() }

    /// `0` when absent, matching spec 05 §1 (no sidecar and rating 0 are indistinguishable).
    public func rating(for url: URL) -> Int { ratings[url] ?? 0 }
    public var currentRating: Int { currentFile.map { rating(for: $0.url) } ?? 0 }

    // MARK: - Opening and closing

    public func openFolder(_ url: URL) {
        // An offline recent (drive unplugged): the launch screen says what to connect.
        guard RecentFolders.isReachable(url) else { return }
        scanTask?.cancel()
        scanGeneration &+= 1
        let generation = scanGeneration

        // The previous folder's shoot stats are persisted under the *previous* folder key and
        // the timer is reset immediately, so a quit mid-scan can never attribute them to `url`.
        let previousTimer = shootTimerState
        persistShootStats()
        resetShootTimer()

        // Spec 01 §10: an empty result changes nothing, so the previous folder (and its
        // `modeStates`, scheduler contents and shoot timer) has to survive until we know.
        let previousFolder = folder
        let previousUnfinished = isReadingDates
        folder = url
        isScanning = true
        isReadingDates = false
        scanProgressText = "Scanning folder..."

        scanTask = Task { [weak self] in
            guard let self else { return }
            let scanner = self.scanner
            let result: ScanResult
            do {
                result = try await scanner.scan(root: url, progress: { fraction in
                    Task { @MainActor [weak self] in
                        guard let self, generation == self.scanGeneration, self.isScanning else { return }
                        self.scanProgressText = "Sorting by date... \(Int(fraction * 100))%"
                    }
                }, provisional: { partial in
                    await MainActor.run { [weak self] in
                        guard let self, generation == self.scanGeneration, !partial.isEmpty else { return }
                        self.showFolder(partial, folder: url)
                        self.isReadingDates = true
                    }
                })
            } catch {
                guard generation == self.scanGeneration else { return }
                self.isScanning = false
                self.scanProgressText = nil
                self.folder = previousFolder
                self.shootTimerState = previousTimer
                if previousUnfinished, let previousFolder { self.openFolder(previousFolder) }
                return
            }
            guard !Task.isCancelled, generation == self.scanGeneration else { return }
            if self.isReadingDates {
                self.applyCaptureDates(result)
                return
            }
            self.finishScan(result, folder: url,
                            previousFolder: previousFolder, previousTimer: previousTimer)
            // This scan replaced the one still reading the previous folder's dates.
            if result.isEmpty, previousUnfinished, let previousFolder { self.openFolder(previousFolder) }
        }
    }

    private func finishScan(_ result: ScanResult, folder url: URL,
                           previousFolder: URL?, previousTimer: ShootTimerState) {
        isScanning = false
        scanProgressText = nil

        guard !result.isEmpty else {
            // Spec 01 §10: nothing changes and the folder is not added to recents. The previous
            // folder, its lists, its loaded images and its shoot timer all stay exactly as they
            // were — the teardown below only runs once we know the scan found something.
            folder = previousFolder
            shootTimerState = previousTimer
            return
        }
        showFolder(result, folder: url)
    }

    /// The capture dates of a folder already on screen have arrived: re-sorts every mode around
    /// the current file. Images are kept by URL, so nothing is decoded again.
    private func applyCaptureDates(_ result: ScanResult) {
        isScanning = false
        isReadingDates = false
        scanProgressText = nil
        let before = state
        for mode in ViewMode.allCases {
            guard var modeState = modeStates[mode] else { continue }
            // Nobody has moved yet: the folder still opens on its first photo, not on the one
            // the provisional order happened to put there.
            let untouched = modeState.index == 0 && modeState.selectedURLs.count <= 1
                && (mode != viewMode || modeState.currentFile?.url == provisionalStart)
            modeState.allFiles = result.files(for: mode)
            modeState.applyFilters(ratings: ratings, faceScores: faceIndex.scores, viewedBefore: viewedBefore)
            if untouched {
                modeState.index = 0
                modeState.selectOnly(index: 0)
            }
            modeStates[mode] = modeState
        }
        provisionalStart = nil
        // Marks are matched by capture time.
        lightroomMarked = lightroomMarks.marked(in: result.files(for: .all))
        ratingsRevision &+= 1
        guard state.files != before.files || state.scenes != before.scenes else { return }
        // The duel holds indices into the old order.
        endDuel()
        selectionRevision &+= 1
        refreshPreloading()
        if let lastGridRange, displayMode == .grid { gridVisibleRange(lastGridRange) }
    }

    /// Puts a scanned folder on screen, replacing the previous one.
    private func showFolder(_ result: ScanResult, folder url: URL) {
        scheduler.closeFolder()
        endDuel()
        lastGridRange = nil
        recents.add(url)
        ratings.removeAll()
        ratingsRevision &+= 1
        ratingsFullyLoaded = false
        pinnedFile = nil
        focusedPane = .right
        // Where to start: where the last visit ended, or, when the same folder is rescanned
        // after a move, the file on screen now. A rescan also keeps this session's views apart.
        var resume: (key: String, mode: ViewMode)?
        if viewedFolder == url {
            resume = currentFile.map { (ViewedStore.key($0.url), viewMode) }
        } else {
            let entry = viewedStore.load(folder: url)
            viewedFolder = url
            viewedBefore = entry.viewed
            viewedNow = []
            savedViewedEntry = entry
            resume = entry.last.map { ($0, entry.mode ?? .raw) }
        }

        var states: [ViewMode: ModeState] = [:]
        for mode in ViewMode.allCases {
            var modeState = ModeState()
            modeState.allFiles = result.files(for: mode)
            modeState.sortOrder = sortOrder
            modeState.groupsScenes = groupScenes
            modeState.unviewedOnly = unviewedOnly
            modeState.applyFilters(ratings: ratings, faceScores: faceIndex.scores, viewedBefore: viewedBefore)
            states[mode] = modeState
        }
        modeStates = states
        lightroomMarked = lightroomMarks.marked(in: result.files(for: .all))
        selectionRevision &+= 1
        viewMode = .raw

        // Spec 01 §10: with no RAW, switch to whichever of JPEG/video has more files, JPEG wins ties.
        if result.raw.isEmpty {
            if !result.jpeg.isEmpty || !result.video.isEmpty {
                viewMode = result.video.count > result.jpeg.count ? .video : .jpeg
            }
        }
        let resumed = resume.map { restorePosition(key: $0.key, mode: $0.mode) } ?? false
        provisionalStart = resumed ? nil : currentFile?.url

        startShootTimer(for: url)
        scheduler.reset(totalFileCount: files.count)
        refreshPreloading()
        restartBackgroundSweep()
        refreshFaceIndex()

        // Deliberate addition (see README): sweep every rating in the background right after a
        // scan so the cached dashboard histogram is complete, not just the files that were
        // rated in this session.
        let generation = scanGeneration
        Task { [weak self] in
            await self?.loadAllRatings()
            guard let self, generation == self.scanGeneration else { return }
            self.saveFolderSummary()
        }
    }

    public func closeFolder() {
        guard modeStates.values.contains(where: { !$0.allFiles.isEmpty }) else { return }
        scanTask?.cancel()
        scanTask = nil
        scanGeneration &+= 1
        persistShootStats()   // shoot timer + dashboard summary
        resetShootTimer()
        scheduler.closeFolder()
        faceIndex.stop()
        endDuel()
        pinnedFile = nil
        focusedPane = .right
        modeStates = Self.emptyModeStates
        ratings.removeAll()
        lightroomMarked = []
        ratingsRevision &+= 1
        selectionRevision &+= 1
        ratingsFullyLoaded = false
        viewedFolder = nil
        viewedBefore = []
        viewedNow = []
        savedViewedEntry = nil
        folder = nil
        viewMode = .raw
        displayMode = .single
        isScanning = false
        isReadingDates = false
        scanProgressText = nil
    }

    // MARK: - Navigation

    public func navigate(by delta: Int) {
        guard !files.isEmpty else { return }
        let target = state.index + delta
        guard target >= 0, target < files.count else { return }
        select(index: target)
    }

    public func jumpToFirst() {
        guard !files.isEmpty else { return }
        select(index: 0)
    }

    public func jumpToLast() {
        guard !files.isEmpty else { return }
        select(index: files.count - 1)
    }

    /// `↓` / `↑` while scenes are grouped: the first file of the next scene, or of the
    /// previous one. Back from the middle of a scene goes to that scene's start first, like
    /// the previous-track button of a player.
    public func navigateScene(by delta: Int) {
        guard let scenes, !files.isEmpty else { return }
        let current = scenes.scene(of: state.index)
        let target: Int
        if delta < 0, state.index > scenes.starts[current] {
            target = current
        } else {
            target = current + delta
        }
        guard target >= 0, target < scenes.count else { return }
        select(index: scenes.starts[target])
    }

    /// `⌥↓` / `⌥↑`, Page Down / Page Up: the first file of the next day, or of the previous
    /// one; back from the middle of a day goes to that day's start first, as with scenes.
    public func navigateDay(by delta: Int) {
        guard let days, !files.isEmpty else { return }
        let current = days.scene(of: state.index)
        let target = delta < 0 && state.index > days.starts[current] ? current : current + delta
        guard target >= 0, target < days.count else { return }
        jumpToDay(target)
    }

    /// A click in the sidebar's day list, or a day key. The grid scrolls that day to the top.
    public func jumpToDay(_ day: Int) {
        guard let days, day >= 0, day < days.count else { return }
        endDuel()
        select(index: days.starts[day])
        dayJumpRevision &+= 1
    }

    /// Bumped on every day jump, so the grid puts the day's header at the top instead of
    /// just scrolling the cell into view.
    public private(set) var dayJumpRevision = 0

    /// One row per day for the sidebar: its first file's date and how many frames it holds,
    /// the frames of collapsed stacks included.
    public var dayList: [(date: Date, count: Int)] {
        guard let days else { return [] }
        let state = self.state
        return (0..<days.count).map { day in
            (files[days.starts[day]].captureDate,
             files[days.range(of: day)].reduce(0) { $0 + state.members(of: $1).count })
        }
    }

    public var currentDay: Int? { days.map { $0.scene(of: state.index) } }

    /// Spec 01 §17: loads every rating from disk, then jumps to the last file rated above 0.
    public func jumpToLastRated() async {
        await loadAllRatings()
        guard let target = files.lastIndex(where: { rating(for: $0.url) > 0 }) else { return }
        select(index: target)
    }

    public func select(index newIndex: Int) {
        guard newIndex >= 0, newIndex < files.count else { return }
        state.index = newIndex
        state.selectOnly(index: newIndex)
        selectionRevision &+= 1
        refreshPreloading()
        // Spec 04 §7: the background thumbnail sweep restarts from the new position.
        restartBackgroundSweep()
        if faceDetection { faceIndex.prioritise(currentFile) }
    }

    /// Grid arrow navigation. Horizontal moves clamp; vertical uses `GridLayout`. Spec 02 §2.
    public func gridMove(dx: Int, dy: Int) {
        guard !files.isEmpty else { return }
        var target = state.index
        if dx != 0 {
            target = min(files.count - 1, max(0, target + dx))
        }
        if dy != 0 {
            target = GridGeometry(scenes: state.gridGroups, columns: gridColumns)
                .moveVertical(index: target, deltaRows: dy)
        }
        guard target != state.index else { return }
        state.index = target
        state.selectOnly(index: target)
        selectionRevision &+= 1
        // Spec 02 §2: grid arrow navigation deliberately does not preload previews; the quick
        // preview only needs the file it shows.
        if quickPreview { scheduler.setCurrent(currentFile) }
    }

    /// `Space` in the grid: show the current file large above the grid, or hide it again.
    public func toggleQuickPreview() {
        guard displayMode == .grid, currentFile != nil || quickPreview else { return }
        quickPreview.toggle()
        if quickPreview { scheduler.setCurrent(currentFile) }
    }

    /// Returns `true` when the quick preview was open, so `Escape` knows it consumed the key.
    @discardableResult
    public func closeQuickPreview() -> Bool {
        guard quickPreview else { return false }
        quickPreview = false
        return true
    }

    // MARK: - Multi-select (mac app addition, no Python-app equivalent)

    /// Click on a grid or filmstrip cell. Shift extends the range from the anchor, Cmd toggles
    /// just that file, otherwise the selection collapses to it. The clicked index always
    /// becomes the current `index`, even when a Cmd-click deselects it.
    public func click(index: Int, modifiers: NSEvent.ModifierFlags) {
        guard index >= 0, index < files.count else { return }
        if modifiers.contains(.shift) {
            state.extendSelection(to: index)
        } else if modifiers.contains(.command) {
            state.toggleSelection(at: index)
        } else {
            state.selectOnly(index: index)
        }
        state.index = index
        selectionRevision &+= 1
        refreshPreloading()
        restartBackgroundSweep()
    }

    /// The selected files, resolved back into current timeline order.
    public var selectedFiles: [MediaFile] {
        let selected = state.selectedURLs
        return state.expanded(files.filter { selected.contains($0.url) })
    }

    public func isSelected(index: Int) -> Bool {
        guard index >= 0, index < files.count else { return false }
        return state.selectedURLs.contains(files[index].url)
    }

    public func selectAll() {
        state.selectAll()
        selectionRevision &+= 1
    }

    /// Collapses the selection to just the current file. Returns `true` when it actually
    /// changed anything, so `Escape` knows whether it consumed the key. Guarding on `count > 1`
    /// is not enough: a Cmd-click can leave a selection of exactly one file that is *not* the
    /// current one (e.g. cmd-click B onto {A}, then cmd-click A off, leaving {B} with B still
    /// current) — that still needs clearing, same as an empty selection would.
    @discardableResult
    public func clearMultiSelection() -> Bool {
        guard let current = currentFile, state.selectedURLs != [current.url] else { return false }
        state.selectOnly(index: state.index)
        selectionRevision &+= 1
        return true
    }

    /// Runs whenever the current file or the display changes, so it also notes what is shown.
    private func refreshPreloading() {
        guard !files.isEmpty else { return }
        noteCurrentFile()
        scheduler.setCurrent(currentFile)
        scheduler.preloadNearby(index: state.index, in: files)
        let first = max(0, state.index - 10)
        let last = min(files.count, state.index + 11)
        scheduler.preloadFilmstrip(range: first..<last, in: files)
    }

    /// Called by the filmstrip when it scrolls: visible range ±5. Spec 04 §7.
    public func filmstripVisibleRange(_ range: Range<Int>) {
        let first = max(0, range.lowerBound - 5)
        let last = min(files.count, range.upperBound + 5)
        guard first < last else { return }
        scheduler.preloadFilmstrip(range: first..<last, in: files)
    }

    public func gridVisibleRange(_ range: Range<Int>) {
        lastGridRange = range
        scheduler.gridVisibleRange(range, in: files,
                                   size: PreviewDecoder.gridThumbnailSize(forPixels: gridCellPixels))
    }

    public func restartBackgroundSweep() {
        scheduler.startBackgroundSweep(from: state.index, in: files)
    }

    // MARK: - Rating

    /// Spec 01 §14. Auto-advances unless already on the last file, and never advances when the
    /// pinned compare pane is the one being rated.
    public func rate(_ value: Int) {
        let clamped = Rating.clamp(value)
        if isCompareActive, focusedPane == .left, let pinned = pinnedFile {
            apply(rating: clamped, to: pinned)
            return
        }
        guard let current = currentFile else { return }
        apply(rating: clamped, to: current)
        if state.index < files.count - 1 {
            select(index: state.index + 1)
        }
    }

    /// Spec 01 §14: `-1` if not already rejected, otherwise `0`.
    public func toggleReject() {
        let target: MediaFile?
        if isCompareActive, focusedPane == .left { target = pinnedFile } else { target = currentFile }
        guard let target else { return }
        rate(rating(for: target.url) == Rating.rejected ? 0 : Rating.rejected)
    }

    public func isMarkedForLightroom(_ url: URL) -> Bool { lightroomMarked.contains(url) }

    /// `P`: marks the photo for the Lightroom collection "raw-viewer", or unmarks it. Targets
    /// like `X`, and a collapsed stack's cover marks every frame of the stack (a bracket
    /// is merged from all of them). Does not advance.
    public func toggleLightroomMark() {
        let target: MediaFile?
        if isCompareActive, focusedPane == .left { target = pinnedFile } else { target = currentFile }
        guard let target, target.kind != .video else { return }
        // A mark is stored under the capture time, which is still a guess here.
        guard !isReadingDates else {
            post(SnackbarEvent(text: "Still reading capture dates, try again in a moment", durationMs: 2500))
            return
        }
        let frames = state.members(of: target)
        let mark = !lightroomMarked.contains(target.url)
        for frame in frames {
            if mark { lightroomMarked.insert(frame.url) } else { lightroomMarked.remove(frame.url) }
        }
        ratingsRevision &+= 1
        let ok = lightroomMarks.set(frames, marked: mark)
        post(SnackbarEvent(text: ok ? (mark ? "Marked for Lightroom \u{201C}\(LightroomMarks.collectionName)\u{201D}"
                                            : "Unmarked for Lightroom \u{201C}\(LightroomMarks.collectionName)\u{201D}")
                                : "Failed to save the Lightroom mark",
                           durationMs: ok ? 1500 : 4000))
        if ok { lightroomSync?.sync(.mark) }
    }

    /// A collapsed stack's cover rates every frame of the stack.
    private func apply(rating value: Int, to file: MediaFile) {
        for frame in state.members(of: file) {
            let previous = rating(for: frame.url)
            ratings[frame.url] = value
            updateShootStats(previous: previous, new: value)
            enqueueWrite(url: frame.url, rating: value, kind: frame.kind)
        }
        ratingsRevision &+= 1
        scheduleFolderSummarySave()
    }

    /// Rates one file from outside the window (the phone), without moving. A file of the open
    /// folder updates the window like a key press; any other file only gets its sidecar
    /// written, through the same queue, so writes to one file never overtake each other.
    public func setRating(_ value: Int, for file: MediaFile) {
        let clamped = Rating.clamp(value)
        if modeStates[.all]?.allFiles.contains(file) == true {
            let previous = rating(for: file.url)
            ratings[file.url] = clamped
            updateShootStats(previous: previous, new: clamped)
            ratingsRevision &+= 1
            scheduleFolderSummarySave()
        }
        enqueueWrite(url: file.url, rating: clamped, kind: file.kind)
    }

    private func enqueueWrite(url: URL, rating value: Int, kind: MediaKind) {
        let writer = ratingWriter
        let previous = writeChain
        let needsTag = kind == .jpeg || kind == .video
        writeChain = Task { [weak self] in
            await previous?.value
            let ok = await writer.write(url: url, rating: value, setGreenTag: needsTag)
            if !ok {
                self?.post(SnackbarEvent(text: "Failed to save rating for \(url.lastPathComponent)",
                                         durationMs: 4000))
            }
        }
    }

    /// Awaits every queued sidecar write. Used before move-rejected and on quit. Spec 05 §8.
    public func flushPendingWrites() async {
        await writeChain?.value
    }

    /// Whole-folder rating sweep, off the main thread, batched. Spec 05 §7.
    public func loadAllRatings() async {
        guard !ratingsFullyLoaded else { return }
        let urls = modeStates[.all]?.allFiles.map(\.url) ?? []
        guard !urls.isEmpty else {
            ratingsFullyLoaded = true
            return
        }
        let writer = ratingWriter
        for batch in stride(from: 0, to: urls.count, by: 200) {
            let slice = Array(urls[batch..<min(batch + 200, urls.count)])
            let loaded = await writer.readRatings(for: slice)
            var changed = false
            for (url, value) in loaded where ratings[url] == nil {
                ratings[url] = value
                changed = true
            }
            if changed { ratingsRevision &+= 1 }
        }
        ratingsFullyLoaded = true
    }

    // MARK: - Filters

    /// Spec 01 §13: every rating is read from disk before a non-zero filter is applied.
    public func setRatingFilter(_ value: Int) async {
        if value != 0 { await loadAllRatings() }
        scheduler.stopBackgroundSweep()
        state.ratingFilter = RatingFilter(value)
        state.applyFilters(ratings: ratings, faceScores: faceIndex.scores, viewedBefore: viewedBefore)
        afterFilterChange()
    }

    public func setFolderFilter(_ name: String?) {
        scheduler.stopBackgroundSweep()
        state.folderFilter = name
        state.applyFilters(ratings: ratings, faceScores: faceIndex.scores, viewedBefore: viewedBefore)
        afterFilterChange()
    }

    /// Mac app addition: no Python-app equivalent. Reorders every mode's timeline, keeping the
    /// current selection where it survives. Persists even with no folder loaded.
    public func setSortOrder(_ order: SortOrder) {
        guard order != sortOrder else { return }
        sortOrder = order
        let scores = faceIndex.scores
        for mode in ViewMode.allCases {
            var modeState = modeStates[mode] ?? ModeState()
            modeState.sortOrder = order
            modeState.applyFilters(ratings: ratings, faceScores: scores, viewedBefore: viewedBefore)
            modeStates[mode] = modeState
        }
        scheduler.stopBackgroundSweep()
        afterFilterChange()
    }

    /// `⇧S`. Grouping follows capture time, so Best Faces keeps one flat list and says so.
    public func toggleScenes() {
        guard sortOrder != .bestFaces else {
            post(SnackbarEvent(text: "Scenes need Oldest First or Newest First", durationMs: 2500))
            return
        }
        groupScenes.toggle()
        for mode in ViewMode.allCases {
            var modeState = modeStates[mode] ?? ModeState()
            modeState.groupsScenes = groupScenes
            modeState.applyFilters(ratings: ratings, faceScores: faceIndex.scores, viewedBefore: viewedBefore)
            modeStates[mode] = modeState
        }
        scheduler.stopBackgroundSweep()
        afterFilterChange()
        if hasLoadedFolder {
            post(SnackbarEvent(text: scenes.map { "\($0.count) scenes" } ?? "Scenes off", durationMs: 1500))
        }
    }

    /// `U`: hide every file a past session already showed large.
    public func toggleUnviewed() {
        unviewedOnly.toggle()
        for mode in ViewMode.allCases {
            var modeState = modeStates[mode] ?? ModeState()
            modeState.unviewedOnly = unviewedOnly
            modeState.applyFilters(ratings: ratings, faceScores: faceIndex.scores, viewedBefore: viewedBefore)
            modeStates[mode] = modeState
        }
        scheduler.stopBackgroundSweep()
        afterFilterChange()
    }

    /// The sidebar's rating rows, in display order: all, unrated, 1+ … 5, rejected.
    public static let ratingFilterValues = [0, RatingFilter.unratedValue, 1, 2, 3, 4, 5, -1]

    /// Files per rating filter value in the current mode, folder and unviewed filter. Ratings
    /// are all read right after the scan, so these are complete once that sweep has run.
    public var ratingCounts: [Int: Int] {
        _ = ratingsRevision
        return state.ratingCounts(values: Self.ratingFilterValues, ratings: ratings, viewedBefore: viewedBefore)
    }

    /// Files of the current mode no past session showed large.
    public var unviewedCount: Int {
        allFiles.reduce(0) { $0 + (viewedBefore.contains(ViewedStore.key($1.url)) ? 0 : 1) }
    }

    /// A finished face sweep brings scores for files that had none, so Best Faces sorts again.
    /// Only when the order actually changes, since `afterFilterChange` drops the thumbnails.
    private func resortByFaces() {
        guard sortOrder == .bestFaces else { return }
        var resorted = state
        resorted.applyFilters(ratings: ratings, faceScores: faceIndex.scores, viewedBefore: viewedBefore)
        guard resorted.files != files else { return }
        scheduler.stopBackgroundSweep()
        state = resorted
        afterFilterChange()
    }

    /// Right-click on a subfolder chip. Spec 01 §4 / 03 §8.
    public func toggleExcluded(_ folderName: String) {
        var excluded = state.excludedFolders
        if excluded.contains(folderName) { excluded.remove(folderName) } else { excluded.insert(folderName) }
        state.excludedFolders = excluded
        state.applyFilters(ratings: ratings, faceScores: faceIndex.scores, viewedBefore: viewedBefore)
        afterFilterChange()
    }

    private func afterFilterChange() {
        // The duel holds indices into `files`, which a filter or sort change reorders.
        endDuel()
        selectionRevision &+= 1
        scheduler.reset(totalFileCount: files.count)
        refreshPreloading()
        restartBackgroundSweep()
    }

    // MARK: - Modes

    /// `toggle: true` is the `J` / `M` / `A` key semantics (pressing it again returns to RAW).
    /// `toggle: false` is the mode-button semantics: a direct switch that is ignored when the
    /// target mode is empty. Spec 01 §4, §19.
    public func switchViewMode(_ mode: ViewMode, toggle: Bool) {
        var target = mode
        if toggle {
            if viewMode == mode {
                target = .raw
            } else if mode == .jpeg, viewMode == .raw,
                      modeStates[.jpeg]?.allFiles.isEmpty ?? true {
                // Spec 01 §19: the guard only fires when leaving RAW — kept as shipped.
                post(SnackbarEvent(text: "No JPEG files found in this folder", durationMs: 2000))
                return
            } else if mode == .all, !modeButtonVisible(.all) {
                return
            }
        } else {
            guard modeButtonVisible(mode) else { return }
        }
        guard target != viewMode else { return }
        exitCompare()
        endDuel()
        viewMode = target
        selectionRevision &+= 1
        scheduler.reset(totalFileCount: files.count)
        refreshPreloading()
        restartBackgroundSweep()
        refreshFaceIndex()
    }

    public func toggleGrid() {
        guard !files.isEmpty || displayMode == .grid else { return }
        if displayMode == .grid {
            displayMode = .single
            refreshPreloading()
        } else {
            exitCompare()
            endDuel()
            displayMode = .grid
        }
    }

    // MARK: - Stacks (mac app addition)

    /// The frames of the stack the current file belongs to, or `nil` when it is a single frame.
    public var currentStack: [MediaFile]? {
        guard let file = currentFile, let cover = state.cover(of: file.url) else { return nil }
        return state.stacks[cover]
    }

    public var isCurrentStackExpanded: Bool {
        guard let file = currentFile, let cover = state.cover(of: file.url) else { return false }
        return state.expandedStacks.contains(cover)
    }

    /// Frames behind a collapsed cover, for the grid and filmstrip badge; 0 for anything else.
    public func collapsedStackSize(_ url: URL) -> Int {
        guard let frames = state.stacks[url], !state.expandedStacks.contains(url) else { return 0 }
        return frames.count
    }

    /// `K`: show the current stack frame by frame, or fold it back into its cover.
    public func toggleStack() {
        guard let file = currentFile else { return }
        guard let cover = state.cover(of: file.url) else {
            post(SnackbarEvent(text: groupScenes ? "Not part of a stack" : "Stacks need Group by Scene (⇧S)",
                               durationMs: 2000))
            return
        }
        if state.expandedStacks.contains(cover) {
            state.expandedStacks.remove(cover)
        } else {
            state.expandedStacks.insert(cover)
        }
        scheduler.stopBackgroundSweep()
        state.applyFilters(ratings: ratings, faceScores: faceIndex.scores, viewedBefore: viewedBefore)
        afterFilterChange()
    }

    /// The sidebar's Single / Grid switch. Single from the duel ends the duel.
    public func showGrid(_ grid: Bool) {
        if grid {
            if displayMode != .grid { toggleGrid() }
        } else if displayMode == .grid {
            toggleGrid()
        } else if displayMode == .duel {
            endDuel()
        }
    }

    // MARK: - Duel (mac app addition, no Python-app equivalent)

    /// Two frames of one scene side by side. The better one stays where it is and the scene's
    /// next frame takes the other slot, until the scene runs out.
    public struct Duel: Equatable, Sendable {
        public var scene: Int
        public var left: Int
        public var right: Int
        /// The frame that arrived last. It is the current file, so its preview loads first and
        /// the scene's next frames preload behind it; the other one was on screen already.
        public var current: Int
        /// The scene's frames still waiting for their turn, in timeline order.
        public var queue: [Int]
        public var round: Int
        public var rounds: Int
    }

    public enum DuelChoice: Sendable {
        case left, right
        /// Both are keepers: both get the winner's rating, the right slot takes the next frame.
        case both
    }

    /// What a duel's winner is rated, unless it already has more.
    public static let duelWinnerRating = 2

    public private(set) var duel: Duel?
    /// One entry per decision, for `undoDuel`: the duel before it and the ratings it replaced.
    @ObservationIgnored private var duelHistory: [(duel: Duel, ratings: [(file: MediaFile, previous: Int)])] = []

    /// `V`: duel the current scene's frames, two at a time. With a rating filter on, only the
    /// frames that pass take part, so `⌘1` then `V` is a second pass over the picks. Turns
    /// scene grouping on when it is off, since the duel is made of scenes.
    public func toggleDuel() {
        if displayMode == .duel {
            endDuel()
            return
        }
        guard !files.isEmpty else { return }
        if scenes == nil { toggleScenes() }
        guard let scenes else { return }
        guard let scene = duelScene(from: scenes.scene(of: state.index), in: scenes) else {
            post(SnackbarEvent(text: "No scene with two frames to compare", durationMs: 2500))
            return
        }
        exitCompare()
        displayMode = .duel
        duelHistory = []
        startDuel(scene: scene, in: scenes)
    }

    /// `←` / `→` / `↓` in the duel.
    public func decideDuel(_ choice: DuelChoice) {
        guard var next = duel, let scenes else { return }
        let before = next
        var changed: [(file: MediaFile, previous: Int)] = []
        func promote(_ index: Int) {
            let file = files[index]
            let previous = rating(for: file.url)
            guard previous < Self.duelWinnerRating else { return }
            changed.append((file, previous))
            apply(rating: Self.duelWinnerRating, to: file)
        }
        if choice == .both {
            promote(next.left)
            promote(next.right)
        }
        guard !next.queue.isEmpty else {
            promote(choice == .right ? next.right : next.left)
            duelHistory.append((before, changed))
            if let scene = duelScene(from: next.scene + 1, in: scenes) {
                startDuel(scene: scene, in: scenes)
            } else {
                endDuel()
                post(SnackbarEvent(text: "All scenes compared", durationMs: 2500))
            }
            return
        }
        let challenger = next.queue.removeFirst()
        if choice == .right { next.left = challenger } else { next.right = challenger }
        next.current = challenger
        next.round += 1
        duelHistory.append((before, changed))
        duel = next
        select(index: challenger)
    }

    /// `⌘Z` in the duel: back to before the last decision, ratings included.
    public func undoDuel() {
        guard displayMode == .duel, let last = duelHistory.popLast() else { return }
        for (file, previous) in last.ratings.reversed() {
            apply(rating: previous, to: file)
        }
        duel = last.duel
        select(index: last.duel.current)
    }

    /// The first scene from `scene` on with at least two frames.
    private func duelScene(from scene: Int, in scenes: Scenes) -> Int? {
        (scene..<scenes.count).first { scenes.range(of: $0).count > 1 }
    }

    private func startDuel(scene: Int, in scenes: Scenes) {
        let frames = Array(scenes.range(of: scene))
        duel = Duel(scene: scene, left: frames[0], right: frames[1], current: frames[1],
                    queue: Array(frames.dropFirst(2)), round: 1, rounds: frames.count - 1)
        select(index: frames[1])
    }

    private func endDuel() {
        duel = nil
        duelHistory = []
        if displayMode == .duel { displayMode = .single }
    }

    // MARK: - Compare

    /// Spec 01 §9: unavailable on a video and with no files. The duel already compares.
    public func toggleCompare() {
        if isCompareActive {
            exitCompare()
            return
        }
        guard displayMode != .duel, let current = currentFile, current.kind != .video else { return }
        pinnedFile = current
        focusedPane = .right
    }

    public func focusPane(_ pane: ComparePane) {
        guard isCompareActive else { return }
        focusedPane = pane
    }

    public func exitCompare() {
        pinnedFile = nil
        focusedPane = .right
    }

    // MARK: - Overlays

    public func toggleSidebar() { showSidebar.toggle() }
    public func toggleFilmstrip() {
        guard !files.isEmpty else { return }
        filmstripVisible.toggle()
    }

    public func toggleFaces() {
        guard faceDetection else {
            post(SnackbarEvent(text: "Face detection is off. Turn it on on the start screen.", durationMs: 3000))
            return
        }
        showFaces.toggle()
    }

    /// Faces show in the single view only; grid, compare and video keep their own chrome.
    public var showsFaces: Bool {
        faceDetection && showFaces && displayMode == .single && !isCompareActive
            && currentFile.map { $0.kind != .video } ?? false
    }

    /// Faces are for stills only; video mode and detection turned off stop the sweep.
    private func refreshFaceIndex() {
        guard faceDetection, let folder, viewMode != .video, !allFiles.isEmpty else {
            faceIndex.stop()
            return
        }
        faceIndex.start(folder: folder, files: allFiles, current: currentFile)
    }

    public func post(_ event: SnackbarEvent) { snackbar = event }
    public func clearSnackbar() { snackbar = nil }

    // MARK: - Move rejected

    /// Spec 01 §23. Returns the confirmation prompt for the UI to show, or `nil` when there is
    /// nothing to move (in which case the snackbar has already been posted).
    public func moveRejected() async -> String? {
        guard folder != nil, !allFiles.isEmpty else { return nil }
        await loadAllRatings()
        await flushPendingWrites()

        let rejected = allFiles.filter { rating(for: $0.url) == Rating.rejected }.map(\.url)
        guard !rejected.isEmpty else {
            post(SnackbarEvent(text: "No rejected files", durationMs: 2000))
            pendingMoveSet = []
            return nil
        }
        pendingMoveSet = MoveRejected.collectMoveSet(rejected)
        let extras = pendingMoveSet.count - rejected.count
        return "Move \(rejected.count) rejected files (+\(extras) sidecars/pairs) to _rejected/?"
    }

    /// Performs the move confirmed by `moveRejected()`, then rescans the folder.
    public func performMoveRejected() async {
        guard let root = folder, !pendingMoveSet.isEmpty else { return }
        let files = pendingMoveSet
        pendingMoveSet = []
        let result = await Task.detached { MoveRejected.moveToRejected(files, root: root) }.value

        if let error = result.error {
            post(SnackbarEvent(text: "Moved \(result.moved), then failed at \(error)", durationMs: 5000))
        } else {
            post(SnackbarEvent(text: "Moved \(result.moved) files to _rejected/", durationMs: 2000))
        }
        exitCompare()
        openFolder(root)
    }

    // MARK: - Move shown

    /// Mac app addition, mirroring `moveRejected()`. Moves every file of the current filtered
    /// timeline (`files`) into `destination`. Returns the confirmation prompt for the UI to
    /// show, or `nil` when there is nothing to move (in which case the snackbar has already
    /// been posted).
    public func moveShownPrompt(to destination: URL) async -> String? {
        guard folder != nil, !files.isEmpty else {
            post(SnackbarEvent(text: "No files to move", durationMs: 2000))
            pendingMoveShownSet = []
            return nil
        }
        await flushPendingWrites()
        pendingMoveShownSet = state.expanded(files).map(\.url)
        return "Move \(pendingMoveShownSet.count) files to \u{201c}\(destination.lastPathComponent)\u{201d}?"
    }

    /// Performs the move confirmed by `moveShownPrompt(to:)`, then rescans the folder.
    public func performMoveShown(to destination: URL) async {
        guard let root = folder, !pendingMoveShownSet.isEmpty else { return }
        let files = pendingMoveShownSet
        pendingMoveShownSet = []
        let result = await Task.detached { MoveFiles.moveToFolder(files, destination: destination) }.value

        if let error = result.error {
            post(SnackbarEvent(text: "Moved \(result.moved), then failed at \(error)", durationMs: 5000))
        } else {
            post(SnackbarEvent(text: "Moved \(result.moved) files to \(destination.lastPathComponent)/", durationMs: 2000))
        }
        exitCompare()
        openFolder(root)
    }

    // MARK: - Integrations (spec 01 §4, §20-22, 06 §5-6)

    /// `O` — reveal the current file in Finder. Spec 01 §21.
    public func revealInFinder() {
        guard let file = currentFile else { return }
        FinderReveal.reveal(file.url)
    }

    /// What `Cmd+L` imports and the catalogs to choose from. Spec 01 §22.
    public struct LightroomImport: Sendable {
        public let files: [URL]
        public let catalogs: [URL]
        /// The catalog for the year most of the files were taken in.
        public let suggested: URL?
    }

    public func lightroomImport() -> LightroomImport? {
        guard !files.isEmpty else { return nil }
        let shown = state.expanded(files)
        let catalogs = lightroomCatalogs?() ?? []
        let calendar = Calendar.current
        let year = Dictionary(grouping: shown, by: { calendar.component(.year, from: $0.captureDate) })
            .max { ($0.value.count, $0.key) < ($1.value.count, $1.key) }?.key
            ?? calendar.component(.year, from: Date())
        return LightroomImport(files: shown.map(\.url), catalogs: catalogs,
                               suggested: LightroomCatalog.suggested(forYear: year, in: catalogs))
    }

    /// `Cmd+L` — hand the whole visible list to Lightroom Classic, into `catalog` when given
    /// (Lightroom switches to it first), else into whatever catalog it opens. Spec 01 §22.
    public func openInLightroom(_ request: LightroomImport, catalog: URL?) async {
        guard let catalog else {
            if !Lightroom.open(files: request.files) {
                post(SnackbarEvent(text: "Adobe Lightroom Classic not found", durationMs: 4000))
            }
            return
        }
        let result = await Lightroom.open(
            files: request.files, in: catalog,
            onStatus: { [weak self] in self?.post(SnackbarEvent(text: $0, durationMs: 300_000)) },
            afterQuit: { [weak self] in
                // Let the collection sync finish with the catalogs before Lightroom opens one.
                self?.lightroomSync?.sync(.lightroomQuit)
                await self?.lightroomSync?.waitForIdle()
            })
        let name = LightroomCatalog.name(catalog)
        switch result {
        case .sent:
            post(SnackbarEvent(text: "Sent \(request.files.count) files to Lightroom \u{00B7} \(name)", durationMs: 2500))
        case .notInstalled:
            post(SnackbarEvent(text: "Adobe Lightroom Classic not found", durationMs: 4000))
        case .stillRunning:
            post(SnackbarEvent(text: "Lightroom did not quit, nothing imported", durationMs: 4000))
        case .catalogDidNotOpen:
            post(SnackbarEvent(text: "Lightroom did not open \(name), nothing imported", durationMs: 4000))
        }
    }

    /// `Cmd+D` — export the currently filtered list to DaVinci Resolve. Spec 06 §5-6.
    /// The busy flag is always cleared, unlike the Python original.
    public func exportToResolve() async {
        guard !files.isEmpty else {
            post(SnackbarEvent(text: "No files to export", durationMs: 2000))
            return
        }
        guard !isExportingToResolve else {
            post(SnackbarEvent(text: "Export already in progress", durationMs: 2000))
            return
        }
        isExportingToResolve = true
        defer {
            isExportingToResolve = false
            resolveStatus = nil
        }

        await loadAllRatings()
        let snapshot = state.expanded(files).map(\.url)
        let ratingSnapshot = ratings
        let name = folder?.lastPathComponent ?? "Untitled"

        let result = await ResolveExport.export(
            files: snapshot,
            ratings: ratingSnapshot,
            folderName: name,
            onStatus: { status in
                Task { @MainActor [weak self] in
                    self?.resolveStatus = status.isEmpty ? nil : status
                }
            })

        switch result {
        case .success(let message):
            post(SnackbarEvent(text: message, durationMs: 4000))
        case .failure(let message):
            post(SnackbarEvent(text: message, durationMs: 5000))
        }
    }

    // MARK: - Shoot timer (spec 05 §11)

    private func startShootTimer(for url: URL) {
        let persisted = ShootStats.load(folder: url)
        shootPersistedElapsed = persisted?.elapsed ?? 0
        shootRatedCount = persisted?.ratedCount ?? 0
        shootLastRatingElapsed = persisted?.lastRatingElapsed
        shootSessionStart = Date()
    }

    private func resetShootTimer() {
        shootPersistedElapsed = 0
        shootRatedCount = 0
        shootLastRatingElapsed = nil
        shootSessionStart = nil
    }

    public var shootElapsed: Double {
        guard let start = shootSessionStart else { return shootPersistedElapsed }
        return shootPersistedElapsed + Date().timeIntervalSince(start)
    }

    public var shootRated: Int { shootRatedCount }

    private func updateShootStats(previous: Int, new: Int) {
        guard shootSessionStart != nil else { return }
        if previous <= 0 && new > 0 {
            shootRatedCount += 1
        } else if previous > 0 && new <= 0 {
            shootRatedCount = max(0, shootRatedCount - 1)
        } else {
            return
        }
        shootLastRatingElapsed = shootElapsed
        writeShootStats()
    }

    private func writeShootStats() {
        guard let folder, shootSessionStart != nil else { return }
        ShootStats.save(ShootStatsEntry(elapsed: shootElapsed,
                                        ratedCount: shootRatedCount,
                                        lastRatingElapsed: shootLastRatingElapsed),
                        folder: folder)
    }

    /// Quit / open / close path: the shoot timer *and* the dashboard summary.
    public func persistShootStats() {
        writeShootStats()
        saveFolderSummary()
        saveFolderPicks()
        saveViewed()
    }

    /// The launch screen card's pictures: the best photos, copied from the thumbnail cache
    /// while the files are still reachable. Once per open / close / quit, not per rating.
    private func saveFolderPicks() {
        guard let folder, hasLoadedFolder else { return }
        let chosen = FolderPicks.choose(modeStates[.all]?.allFiles ?? []) { rating(for: $0) }
        let cache = DiskThumbnailCache.shared
        let images = chosen.compactMap { file in
            cache.get(file.url, size: PreviewDecoder.gridThumbnailSize)
                ?? cache.get(file.url, size: PreviewDecoder.filmstripThumbnailSize)
        }
        picks.save(images, for: folder)
    }

    /// The pictures saved for a recent folder, best first; empty when it has none yet.
    public func folderPicks(for url: URL) -> [CGImage] { picks.load(folder: url) }

    /// Drops a folder from the recent list, with its launch screen pictures.
    public func removeRecent(_ url: URL) {
        recents.remove(url)
        picks.remove(folder: url)
    }

    // MARK: - Viewed files (mac app addition)

    /// Marks the current file viewed (single view, duel and compare show it large; the grid
    /// only a thumbnail) and saves it as the place to come back to, 2 s after the last move.
    private func noteCurrentFile() {
        guard viewedFolder != nil, let file = currentFile else { return }
        if displayMode != .grid {
            for frame in state.members(of: file) { viewedNow.insert(ViewedStore.key(frame.url)) }
        }
        viewedSaveTask?.cancel()
        viewedSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.saveViewed()
        }
    }

    /// Writes the viewed files and the current position of `viewedFolder`, when they changed.
    private func saveViewed() {
        viewedSaveTask?.cancel()
        viewedSaveTask = nil
        guard let viewedFolder else { return }
        let entry = ViewedStore.Entry(viewed: viewedBefore.union(viewedNow),
                                      last: currentFile.map { ViewedStore.key($0.url) },
                                      mode: viewMode)
        guard entry != savedViewedEntry else { return }
        viewedStore.save(entry, folder: viewedFolder)
        savedViewedEntry = entry
    }

    /// Opens `mode` on the file `key` names, when that mode still holds it; otherwise the
    /// folder starts at the beginning as before.
    private func restorePosition(key: String, mode: ViewMode) -> Bool {
        for candidate in [mode, viewMode] {
            guard let state = modeStates[candidate],
                  let index = state.files.firstIndex(where: { ViewedStore.key($0.url) == key }) else { continue }
            viewMode = candidate
            self.state.index = index
            self.state.selectOnly(index: index)
            return true
        }
        return false
    }

    // MARK: - Folder summary (empty-state dashboard)

    /// Counts and rating histogram of the folder that is open right now, or `nil` when there
    /// is none. Ratings come from `rating(for:)`, so the histogram is only as complete as the
    /// ratings loaded so far — `finishScan` kicks off a full sweep for exactly that reason.
    public func currentFolderSummary() -> FolderSummary? {
        guard folder != nil, hasLoadedFolder else { return nil }
        var histogram: [Int: Int] = [:]
        for file in modeStates[.all]?.allFiles ?? [] {
            histogram[rating(for: file.url), default: 0] += 1
        }
        return FolderSummary(raw: modeStates[.raw]?.allFiles.count ?? 0,
                             jpeg: modeStates[.jpeg]?.allFiles.count ?? 0,
                             video: modeStates[.video]?.allFiles.count ?? 0,
                             ratings: histogram,
                             updatedAt: Date())
    }

    /// Writes the current folder's summary through to disk and refreshes the in-memory cache.
    public func saveFolderSummary() {
        summarySaveTask?.cancel()
        summarySaveTask = nil
        guard let folder, let summary = currentFolderSummary() else { return }
        summaryStore.save(summary, for: folder)
        summaryCache?[folder.standardizedFileURL.path] = summary
    }

    /// Stores the summary of a folder that is not open, worked out elsewhere (the phone).
    public func saveFolderSummary(_ summary: FolderSummary, for folder: URL) {
        summaryStore.save(summary, for: folder)
        summaryCache?[folder.standardizedFileURL.path] = summary
    }

    /// Rating keys arrive in bursts while culling; one write a second is plenty.
    private func scheduleFolderSummarySave() {
        summarySaveTask?.cancel()
        summarySaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.saveFolderSummary()
        }
    }

    /// The cached summary for a recent folder, or `nil` when it was never open in this app.
    public func folderSummary(for url: URL) -> FolderSummary? {
        if summaryCache == nil { summaryCache = summaryStore.loadAll() }
        return summaryCache?[url.standardizedFileURL.path]
    }

    /// Every folder that was ever open in this app, most recently updated first.
    public func summarizedFolders() -> [URL] {
        if summaryCache == nil { summaryCache = summaryStore.loadAll() }
        return (summaryCache ?? [:])
            .sorted { $0.value.updatedAt > $1.value.updatedAt }
            .map { URL(fileURLWithPath: $0.key, isDirectory: true) }
    }

    /// Drops the in-memory cache so the next read picks the file up again. The empty state
    /// calls this when it appears.
    public func reloadFolderSummaries() {
        summaryCache = summaryStore.loadAll()
    }

    /// `H:MM:SS` when there is at least an hour, otherwise `M:SS`, seconds truncated. Spec 01 §6.
    public static func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// Body of the shoot stats overlay. Spec 01 §6.
    public func statsLines() -> [String] {
        guard shootSessionStart != nil else {
            return ["No shoot active.", "Open a folder to start tracking."]
        }
        var lines = [
            "Folder:      \(folder?.lastPathComponent ?? "-")",
            "Elapsed:     \(Self.formatDuration(shootElapsed))",
            "Rated:       \(shootRatedCount) / \(allFiles.count)",
        ]
        // Spec 01 §6: both lines are always present; `-` stands in for "not computable yet".
        if let last = shootLastRatingElapsed {
            lines.append("To last rate: \(Self.formatDuration(last))")
            if shootRatedCount > 0 {
                lines.append(String(format: "Avg/rate:    %.1fs", last / Double(shootRatedCount)))
            } else {
                lines.append("Avg/rate:    -")
            }
        } else {
            lines.append("To last rate: -")
            lines.append("Avg/rate:    -")
        }
        return lines
    }

    // MARK: - Overlay text (spec 01 §4)

    /// `"7/137  (≥3★)  [X100VI]"` / `"  [excl. DJI, R5]"`.
    public var positionText: String {
        guard !files.isEmpty else { return "" }
        var text = "\(state.index + 1)/\(files.count)"
        if let scenes { text += "  ·  Scene \(scenes.scene(of: state.index) + 1)/\(scenes.count)" }
        if let duel { text += "  ·  Duel \(duel.round)/\(duel.rounds)" }
        if let badge = state.ratingFilter.badgeText { text += "  (\(badge))" }
        if state.unviewedOnly { text += "  (unviewed)" }
        if let folderFilter = state.folderFilter {
            text += "  [\(folderFilter)]"
        } else if !state.excludedFolders.isEmpty {
            text += "  [excl. \(state.excludedFolders.sorted().joined(separator: ", "))]"
        }
        return text
    }

    /// `"{filename}  |  {YYYY-MM-DD HH:MM}  |  {stars}"`.
    /// The current file's capture date for the info row. See `formatCaptureDate`.
    public var captureDateText: String {
        currentFile.map { Self.formatCaptureDate($0.captureDate) } ?? ""
    }

    /// `Sat, 20 Sep · 11:50` in the user's locale; the year only shows when it is not this year.
    public static func formatCaptureDate(_ date: Date, now: Date = Date(), locale: Locale = .current,
                                         calendar: Calendar = .current) -> String {
        var day = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            .weekday(.abbreviated).day().month(.abbreviated)
        if !calendar.isDate(date, equalTo: now, toGranularity: .year) { day = day.year() }
        let time = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar,
                                    timeZone: calendar.timeZone)
        return "\(date.formatted(day)) · \(date.formatted(time))"
    }

    /// `"≥3★ · 42/137"` for the toolbar's filter badge, or `nil` when no rating filter is active.
    public var filterBadgeText: String? {
        let parts = [state.ratingFilter.badgeText, state.unviewedOnly ? "Unviewed" : nil].compactMap { $0 }
        guard !parts.isEmpty else { return nil }
        return "\(parts.joined(separator: " · ")) · \(files.count)/\(allFiles.count)"
    }

    /// `"RAW (137)"`, or the bare label when that mode has no files (the button is then hidden).
    public func modeButtonLabel(_ mode: ViewMode) -> String {
        let count = modeStates[mode]?.files.count ?? 0
        return count > 0 ? "\(mode.buttonLabel) (\(count))" : mode.buttonLabel
    }

    /// Files the mode's timeline holds right now.
    public func modeFileCount(_ mode: ViewMode) -> Int { modeStates[mode]?.files.count ?? 0 }

    /// `ALL` only earns its button once it mixes at least two kinds; with one it would just
    /// repeat that kind's button.
    public func modeButtonVisible(_ mode: ViewMode) -> Bool {
        guard mode == .all else { return (modeStates[mode]?.files.count ?? 0) > 0 }
        let kinds = Set(modeStates[.all]?.files.map(\.kind) ?? [])
        return kinds.count > 1
    }

    /// Chips render only when there is more than one distinct subfolder. Spec 03 §7.
    public var showsSubfolderChips: Bool { state.subfolderCounts.count > 1 }

    /// Named chips, sorted by name, with their raw scan counts (which deliberately ignore the
    /// rating filter, as shipped) and their exclusion state. Spec 01 §4.
    public func subfolderChips() -> [(name: String, count: Int, excluded: Bool)] {
        state.subfolderCounts.map {
            (name: $0.name, count: $0.count, excluded: state.excludedFolders.contains($0.name))
        }
    }

    /// The `All (N)` count: unfiltered total minus everything in excluded subfolders.
    public var allChipCount: Int { state.allChipCount }

    public var windowTitle: String { folder == nil ? "RAW Viewer" : viewMode.windowTitle }
}
