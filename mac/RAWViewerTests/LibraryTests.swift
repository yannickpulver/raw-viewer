import XCTest
@testable import RAWViewer

@MainActor
final class LibraryTests: XCTestCase {
    private var root: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var library: Library!
    private var summaryFile: URL!
    private var summaryStore: FolderSummaryStore!
    private var viewedStore: ViewedStore!

    override func setUp() async throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("library-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        suiteName = "RAWViewerTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: Preferences.Keys.didImportLegacyCache)

        summaryFile = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("summaries-\(UUID().uuidString).json")
        summaryStore = FolderSummaryStore(file: summaryFile)
        viewedStore = ViewedStore(directory: root.appendingPathComponent("viewed", isDirectory: true))

        let preferences = Preferences(defaults: defaults)
        library = Library(preferences: preferences,
                          recents: RecentFolders(defaults: defaults),
                          summaryStore: summaryStore,
                          viewedStore: viewedStore)
    }

    override func tearDown() async throws {
        library = nil
        try? FileManager.default.removeItem(at: summaryFile)
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func touch(_ relative: String) -> URL {
        let url = root.appendingPathComponent(relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8))
        return url
    }

    private func openAndWait(_ folder: URL) async throws {
        library.openFolder(folder)
        for _ in 0..<600 {
            if !library.isScanning { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("scan did not finish")
    }

    private func seedRawFolder(count: Int = 4) async throws {
        for index in 0..<count { touch(String(format: "IMG_%04d.cr3", index)) }
        try await openAndWait(root)
    }

    // MARK: - Opening

    func testOpenFolderPopulatesRawModeAndRecents() async throws {
        try await seedRawFolder()
        XCTAssertEqual(library.viewMode, .raw)
        XCTAssertEqual(library.files.count, 4)
        XCTAssertEqual(library.index, 0)
        XCTAssertEqual(library.recentFolders.first?.path, root.standardizedFileURL.path)
    }

    func testFaceDetectionSweepsTheFolderOnlyWhileOn() async throws {
        let faceIndex = FaceIndex(cache: FaceCache(directory: root.appendingPathComponent("face-cache")))
        library = Library(preferences: Preferences(defaults: defaults),
                          recents: RecentFolders(defaults: defaults),
                          summaryStore: summaryStore,
                          viewedStore: viewedStore,
                          faceIndex: faceIndex)
        try await seedRawFolder(count: 2)
        XCTAssertNil(faceIndex.faces(for: library.files[0].url))

        library.faceDetection = true
        XCTAssertTrue(library.showsFaces)
        await faceIndex.waitForSweep()
        // The seeded files are not images, so each one is analysed and has no faces.
        XCTAssertEqual(library.files.map { faceIndex.faces(for: $0.url) }, [[], []])

        // `F` only hides them; the results stay.
        library.toggleFaces()
        XCTAssertFalse(library.showsFaces)
        XCTAssertNotNil(faceIndex.faces(for: library.files[0].url))

        library.faceDetection = false
        XCTAssertNil(faceIndex.faces(for: library.files[0].url))
    }

    func testShowFacesNeedsDetection() async throws {
        try await seedRawFolder(count: 1)
        let before = library.showFaces
        library.toggleFaces()
        XCTAssertEqual(library.showFaces, before)
        XCTAssertFalse(library.showsFaces)
        XCTAssertNotNil(library.snackbar)
    }

    func testEmptyFolderIsNotAddedToRecents() async throws {
        touch("notes.txt")
        try await openAndWait(root)
        XCTAssertTrue(library.files.isEmpty)
        XCTAssertTrue(library.recentFolders.isEmpty)
    }

    /// Spec 01 §10: with no RAW, switch to whichever of JPEG/video has more files (JPEG wins ties).
    func testAutoSwitchesToVideoWhenItHasMoreFiles() async throws {
        touch("a.jpg")
        touch("b.mov")
        touch("c.mov")
        try await openAndWait(root)
        XCTAssertEqual(library.viewMode, .video)
    }

    func testAutoSwitchesToJPEGOnTies() async throws {
        touch("a.jpg")
        touch("b.mov")
        try await openAndWait(root)
        XCTAssertEqual(library.viewMode, .jpeg)
    }

    func testCloseFolderResetsEverything() async throws {
        try await seedRawFolder()
        library.closeFolder()
        XCTAssertNil(library.folder)
        XCTAssertTrue(library.files.isEmpty)
        XCTAssertEqual(library.viewMode, .raw)
        XCTAssertEqual(library.displayMode, .single)
    }

    // MARK: - Navigation

    func testNavigateDoesNotWrap() async throws {
        try await seedRawFolder()
        library.navigate(by: -1)
        XCTAssertEqual(library.index, 0)
        library.jumpToLast()
        XCTAssertEqual(library.index, 3)
        library.navigate(by: 1)
        XCTAssertEqual(library.index, 3)
        library.jumpToFirst()
        XCTAssertEqual(library.index, 0)
    }

    func testGridMoveUsesGridLayout() async throws {
        for index in 0..<10 { touch(String(format: "IMG_%04d.cr3", index)) }
        try await openAndWait(root)
        library.gridColumns = 4
        library.gridMove(dx: 0, dy: 1)
        XCTAssertEqual(library.index, 4)
        library.gridMove(dx: 1, dy: 0)
        XCTAssertEqual(library.index, 5)
        library.gridMove(dx: 0, dy: 1)
        XCTAssertEqual(library.index, 9)   // clamps into the partial last row
        library.gridMove(dx: 0, dy: 1)
        XCTAssertEqual(library.index, 9)   // already on the last row
    }


    // MARK: - Folder summary (empty-state dashboard)

    func testFolderSummaryCountsKindsAndRatings() async throws {
        touch("a.cr3"); touch("b.cr3"); touch("c.cr3")
        touch("d.jpg"); touch("e.jpg")
        touch("f.mov")
        try await openAndWait(root)

        library.rate(5)                     // a.cr3, advances to b
        library.rate(3)                     // b.cr3, advances to c
        library.toggleReject()              // c.cr3
        library.switchViewMode(.jpeg, toggle: false)
        library.rate(3)                     // d.jpg

        let summary = try XCTUnwrap(library.currentFolderSummary())
        XCTAssertEqual(summary.raw, 3)
        XCTAssertEqual(summary.jpeg, 2)
        XCTAssertEqual(summary.video, 1)
        XCTAssertEqual(summary.total, 6)
        XCTAssertEqual(summary.rated(stars: 5), 1)
        XCTAssertEqual(summary.rated(stars: 3), 2)
        XCTAssertEqual(summary.rated(stars: 4), 0)
        XCTAssertEqual(summary.rated(stars: Rating.rejected), 1)
        XCTAssertEqual(summary.rated(stars: Rating.unrated), 2)
    }

    func testFolderSummaryIsSavedOnCloseAndReadBack() async throws {
        touch("a.cr3"); touch("b.cr3"); touch("c.jpg")
        try await openAndWait(root)
        library.rate(4)
        await library.flushPendingWrites()

        library.closeFolder()

        let stored = try XCTUnwrap(summaryStore.load(folder: root))
        XCTAssertEqual(stored.raw, 2)
        XCTAssertEqual(stored.jpeg, 1)
        XCTAssertEqual(stored.rated(stars: 4), 1)

        library.reloadFolderSummaries()
        XCTAssertEqual(library.folderSummary(for: root), stored)
        XCTAssertNil(library.folderSummary(for: root.appendingPathComponent("nope")))
    }

    func testNoSummaryWithoutAnOpenFolder() async throws {
        XCTAssertNil(library.currentFolderSummary())
    }

    // MARK: - Rating

    func testRateAutoAdvancesExceptOnLast() async throws {
        try await seedRawFolder()
        library.rate(3)
        XCTAssertEqual(library.index, 1)
        XCTAssertEqual(library.rating(for: library.files[0].url), 3)

        library.jumpToLast()
        library.rate(5)
        XCTAssertEqual(library.index, 3, "no advance on the last file")
        await library.flushPendingWrites()
        XCTAssertEqual(XMPSidecar.read(library.files[3].url), 5)
    }

    func testToggleRejectRoundTrips() async throws {
        try await seedRawFolder()
        let first = library.files[0]
        library.toggleReject()
        XCTAssertEqual(library.rating(for: first.url), -1)
        library.select(index: 0)
        library.toggleReject()
        XCTAssertEqual(library.rating(for: first.url), 0)
    }

    func testRatingThePinnedPaneDoesNotAdvance() async throws {
        try await seedRawFolder()
        library.select(index: 1)
        library.toggleCompare()
        XCTAssertTrue(library.isCompareActive)
        library.focusPane(.left)
        library.rate(4)
        XCTAssertEqual(library.index, 1)
        XCTAssertEqual(library.rating(for: library.files[1].url), 4)
        library.exitCompare()
        XCTAssertFalse(library.isCompareActive)
    }

    func testCompareIsUnavailableInVideoMode() async throws {
        touch("a.mov")
        touch("b.mov")
        try await openAndWait(root)
        XCTAssertEqual(library.viewMode, .video)
        library.toggleCompare()
        XCTAssertFalse(library.isCompareActive)
    }

    // MARK: - Filters

    func testRatingFilterLoadsRatingsFromDiskAndFilters() async throws {
        // Sidecars are written before the scan: like the shipped app, ratings discovered in
        // memory win over disk, so a sidecar written behind the app's back is not re-read.
        for index in 0..<4 { touch(String(format: "IMG_%04d.cr3", index)) }
        XMPSidecar.write(root.appendingPathComponent("IMG_0002.cr3"), rating: 4)
        try await openAndWait(root)
        await library.setRatingFilter(3)
        XCTAssertEqual(library.files.map(\.name), ["IMG_0002.cr3"])
        XCTAssertEqual(library.filterBadgeText, "≥3★ · 1/4")
        await library.setRatingFilter(0)
        XCTAssertEqual(library.files.count, 4)
    }

    func testSubfolderFilterAndExclusion() async throws {
        touch("A/a.cr3")
        touch("A/b.cr3")
        touch("B/c.cr3")
        try await openAndWait(root)
        XCTAssertTrue(library.showsSubfolderChips)
        XCTAssertEqual(library.allChipCount, 3)

        library.toggleExcluded("B")
        XCTAssertEqual(library.files.count, 2)
        XCTAssertEqual(library.allChipCount, 2)
        XCTAssertTrue(library.subfolderChips().contains { $0.name == "B" && $0.excluded })
        XCTAssertTrue(library.positionText.hasSuffix("[excl. B]"))

        library.setFolderFilter("B")
        XCTAssertEqual(library.files.map(\.name), ["c.cr3"])
        XCTAssertTrue(library.positionText.hasSuffix("[B]"))

        library.setFolderFilter(nil)
        library.toggleExcluded("B")
        XCTAssertEqual(library.files.count, 3)
    }

    // MARK: - Modes

    func testJPEGToggleGuardPostsSnackbar() async throws {
        try await seedRawFolder()
        library.switchViewMode(.jpeg, toggle: true)
        XCTAssertEqual(library.viewMode, .raw)
        XCTAssertEqual(library.snackbar?.text, "No JPEG files found in this folder")
        XCTAssertEqual(library.snackbar?.durationMs, 2000)
    }

    func testJPEGToggleSwitchesAndTogglesBack() async throws {
        touch("a.cr3")
        touch("b.jpg")
        try await openAndWait(root)
        library.switchViewMode(.jpeg, toggle: true)
        XCTAssertEqual(library.viewMode, .jpeg)
        library.switchViewMode(.jpeg, toggle: true)
        XCTAssertEqual(library.viewMode, .raw)
    }

    func testModeButtonIgnoresEmptyMode() async throws {
        try await seedRawFolder()
        library.switchViewMode(.video, toggle: false)
        XCTAssertEqual(library.viewMode, .raw)
        XCTAssertEqual(library.modeButtonLabel(.raw), "RAW (4)")
        XCTAssertEqual(library.modeButtonLabel(.video), "MOV")
        XCTAssertFalse(library.modeButtonVisible(.video))
    }

    func testModeStateSurvivesRoundTrip() async throws {
        touch("a.cr3")
        touch("b.cr3")
        touch("c.jpg")
        touch("d.jpg")
        try await openAndWait(root)
        library.select(index: 1)
        library.switchViewMode(.jpeg, toggle: true)
        XCTAssertEqual(library.index, 0)
        library.select(index: 1)
        library.switchViewMode(.jpeg, toggle: true)
        XCTAssertEqual(library.viewMode, .raw)
        XCTAssertEqual(library.index, 1, "RAW selection survived the round trip")
    }

    func testAllModeMergesEveryKindInDateOrder() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for (offset, name) in ["c.mov", "a.cr3", "d.jpg", "b.cr3"].enumerated() {
            let date = start.addingTimeInterval(Double(offset))
            try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date],
                                                  ofItemAtPath: touch(name).path)
        }
        try await openAndWait(root)
        XCTAssertTrue(library.modeButtonVisible(.all))
        XCTAssertEqual(library.modeButtonLabel(.all), "ALL (4)")

        library.switchViewMode(.all, toggle: true)
        XCTAssertEqual(library.viewMode, .all)
        XCTAssertEqual(library.files.map(\.name), ["c.mov", "a.cr3", "d.jpg", "b.cr3"])

        // Compare refuses a video, even inside ALL.
        library.toggleCompare()
        XCTAssertFalse(library.isCompareActive)
        library.select(index: 1)
        library.toggleCompare()
        XCTAssertTrue(library.isCompareActive)

        library.switchViewMode(.all, toggle: true)
        XCTAssertEqual(library.viewMode, .raw)
    }

    func testAllModeNeedsTwoKinds() async throws {
        try await seedRawFolder()
        XCTAssertFalse(library.modeButtonVisible(.all))
        library.switchViewMode(.all, toggle: true)
        XCTAssertEqual(library.viewMode, .raw)
        library.switchViewMode(.all, toggle: false)
        XCTAssertEqual(library.viewMode, .raw)
    }

    func testToggleGridExitsCompare() async throws {
        try await seedRawFolder()
        library.toggleCompare()
        library.toggleGrid()
        XCTAssertEqual(library.displayMode, .grid)
        XCTAssertFalse(library.isCompareActive)
        library.toggleGrid()
        XCTAssertEqual(library.displayMode, .single)
    }

    // MARK: - Multi-select

    func testPlainClickCollapsesSelectionAndBecomesCurrent() async throws {
        try await seedRawFolder()
        library.selectAll()
        library.click(index: 2, modifiers: [])
        XCTAssertEqual(library.index, 2)
        XCTAssertEqual(library.selectedFiles.map(\.url), [library.files[2].url])
    }

    func testShiftClickExtendsRangeFromAnchor() async throws {
        try await seedRawFolder()
        library.click(index: 1, modifiers: [])
        library.click(index: 3, modifiers: .shift)
        XCTAssertEqual(library.index, 3)
        XCTAssertEqual(library.selectedFiles.map(\.name), ["IMG_0001.cr3", "IMG_0002.cr3", "IMG_0003.cr3"])
    }

    func testCommandClickTogglesAndStaysCurrentEvenWhenDeselected() async throws {
        try await seedRawFolder()
        library.click(index: 0, modifiers: [])
        library.click(index: 1, modifiers: .command)
        XCTAssertEqual(library.selectedFiles.map(\.name), ["IMG_0000.cr3", "IMG_0001.cr3"])
        XCTAssertEqual(library.index, 1)

        // Cmd-clicking the current file back out of the selection still leaves it current.
        library.click(index: 1, modifiers: .command)
        XCTAssertEqual(library.selectedFiles.map(\.name), ["IMG_0000.cr3"])
        XCTAssertEqual(library.index, 1)
    }

    func testSelectAllSelectsEveryFile() async throws {
        try await seedRawFolder()
        library.selectAll()
        XCTAssertEqual(library.selectedFiles.count, 4)
    }

    func testClearMultiSelectionCollapsesToCurrentAndReportsWhetherItDidAnything() async throws {
        try await seedRawFolder()
        XCTAssertFalse(library.clearMultiSelection(), "a single-file selection has nothing to clear")

        library.selectAll()
        XCTAssertTrue(library.clearMultiSelection())
        XCTAssertEqual(library.selectedFiles.map(\.url), [library.currentFile?.url])
    }

    /// A `count > 1` guard misses a selection of exactly one file that is not the current one:
    /// cmd-click B onto {A} (current A) gives {A,B} current B; cmd-clicking A back off gives
    /// {B} with B still current — one file selected, and it happens to match `index`, but the
    /// stale case (selection of one file that is NOT current) still needs to be clearable.
    func testClearMultiSelectionHandlesASingleNonCurrentFile() async throws {
        try await seedRawFolder()
        library.click(index: 0, modifiers: [])              // current A, selection {A}
        library.click(index: 1, modifiers: .command)         // current B, selection {A,B}
        library.click(index: 0, modifiers: .command)         // current A, selection {B}
        XCTAssertEqual(library.selectedFiles.map(\.url), [library.files[1].url])
        XCTAssertEqual(library.index, 0)

        XCTAssertTrue(library.clearMultiSelection())
        XCTAssertEqual(library.selectedFiles.map(\.url), [library.currentFile?.url])
    }

    /// Arrow navigation and `select(index:)` always collapse the selection to the landed file.
    func testNavigateCollapsesSelectionToTheLandedFile() async throws {
        try await seedRawFolder()
        library.selectAll()
        library.navigate(by: 1)
        XCTAssertEqual(library.selectedFiles.map(\.url), [library.currentFile?.url])
    }

    func testGridMoveCollapsesSelectionToTheLandedFile() async throws {
        for index in 0..<10 { touch(String(format: "IMG_%04d.cr3", index)) }
        try await openAndWait(root)
        library.gridColumns = 4
        library.selectAll()
        library.gridMove(dx: 1, dy: 0)
        XCTAssertEqual(library.selectedFiles.map(\.url), [library.currentFile?.url])
    }

    // MARK: - Jump to last rated

    func testJumpToLastRatedIgnoresRejected() async throws {
        for index in 0..<4 { touch(String(format: "IMG_%04d.cr3", index)) }
        XMPSidecar.write(root.appendingPathComponent("IMG_0001.cr3"), rating: 2)
        XMPSidecar.write(root.appendingPathComponent("IMG_0003.cr3"), rating: -1)
        try await openAndWait(root)
        await library.jumpToLastRated()
        XCTAssertEqual(library.index, 1)
    }

    // MARK: - Move rejected

    func testMoveRejectedPromptAndExecution() async throws {
        touch("IMG_0001.cr3")
        touch("IMG_0001.jpg")
        touch("IMG_0002.cr3")
        XMPSidecar.write(root.appendingPathComponent("IMG_0001.cr3"), rating: -1)
        try await openAndWait(root)

        let prompt = await library.moveRejected()
        // The rejected .cr3 drags its .jpg sibling and its .xmp sidecar along.
        XCTAssertEqual(prompt, "Move 1 rejected files (+2 sidecars/pairs) to _rejected/?")

        await library.performMoveRejected()
        for _ in 0..<600 where library.isScanning {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("_rejected/IMG_0001.cr3").path))
        XCTAssertEqual(library.files.map(\.name), ["IMG_0002.cr3"])
    }

    func testMoveRejectedWithNothingRejectedPostsSnackbar() async throws {
        try await seedRawFolder()
        let prompt = await library.moveRejected()
        XCTAssertNil(prompt)
        XCTAssertEqual(library.snackbar?.text, "No rejected files")
    }

    // MARK: - Overlay text

    func testCaptureDateDropsTheYearOnlyWithinThisYear() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let shot = calendar.date(from: DateComponents(year: 2026, month: 9, day: 20, hour: 11, minute: 50))!
        let sameYear = calendar.date(from: DateComponents(year: 2026, month: 9, day: 23))!
        let nextYear = calendar.date(from: DateComponents(year: 2027, month: 1, day: 2))!
        let german = Locale(identifier: "de_CH")
        XCTAssertEqual(Library.formatCaptureDate(shot, now: sameYear, locale: german, calendar: calendar),
                       "So. 20. Sept. · 11:50")
        XCTAssertEqual(Library.formatCaptureDate(shot, now: nextYear, locale: german, calendar: calendar),
                       "So. 20. Sept. 2026 · 11:50")
    }

    func testPositionAndInfoText() async throws {
        try await seedRawFolder()
        XCTAssertEqual(library.positionText, "1/4")
        library.rate(3)
        XCTAssertEqual(library.positionText, "2/4")
        library.select(index: 0)
        XCTAssertEqual(library.captureDateText, Library.formatCaptureDate(library.currentFile!.captureDate))
        XCTAssertEqual(Rating.stars(library.currentRating), "★★★☆☆")
        XCTAssertNil(library.filterBadgeText)
        XCTAssertEqual(library.windowTitle, "RAW Viewer")
    }

    func testPreferencesPersistAcrossInstances() async throws {
        library.toggleSidebar()
        XCTAssertFalse(library.showSidebar)
        let second = Library(preferences: Preferences(defaults: defaults),
                             recents: RecentFolders(defaults: defaults))
        XCTAssertFalse(second.showSidebar)
        XCTAssertTrue(second.filmstripVisible)
    }

    /// Mac app addition: newest-first reverses the timeline and persists across instances.
    func testNewestFirstReversesFilesAndPersists() async throws {
        try await seedRawFolder()
        let original = library.files.map(\.name)
        library.setSortOrder(.newestFirst)
        XCTAssertEqual(library.files.map(\.name), original.reversed())

        let second = Library(preferences: Preferences(defaults: defaults),
                             recents: RecentFolders(defaults: defaults))
        XCTAssertEqual(second.sortOrder, .newestFirst)
    }

    /// The old Newest First toggle carries over into the sort order.
    func testLegacyNewestFirstPreferenceMigrates() {
        defaults.set(true, forKey: Preferences.Keys.newestFirst)
        XCTAssertEqual(Preferences(defaults: defaults).sortOrder, .newestFirst)
        defaults.set(false, forKey: Preferences.Keys.newestFirst)
        XCTAssertEqual(Preferences(defaults: defaults).sortOrder, .oldestFirst)
    }

    /// Best Faces sorts again once the face sweep is done, and falls back when detection goes off.
    func testBestFacesResortsWhenTheSweepFinishes() async throws {
        let cache = FaceCache(directory: root.appendingPathComponent("face-cache"))
        let faceIndex = FaceIndex(cache: cache)
        library = Library(preferences: Preferences(defaults: defaults),
                          recents: RecentFolders(defaults: defaults),
                          summaryStore: summaryStore,
                          viewedStore: viewedStore,
                          faceIndex: faceIndex)
        try await seedRawFolder(count: 4)
        let files = library.files
        let rect = CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
        func entry(_ file: MediaFile, _ faces: [Face]) throws -> (String, FaceCache.Entry) {
            (file.url.path, .init(mtime: try XCTUnwrap(FaceCache.mtime(of: file.url)), faces: faces))
        }
        cache.save(Dictionary(uniqueKeysWithValues: [
            try entry(files[0], [Face(rect: rect, quality: 0.3, eyesClosed: false)]),
            try entry(files[1], [Face(rect: rect, quality: 0.9, eyesClosed: true)]),
            try entry(files[2], [Face(rect: rect, quality: 0.9, eyesClosed: false)]),
        ]), folder: try XCTUnwrap(library.folder))

        library.faceDetection = true
        library.setSortOrder(.bestFaces)
        await faceIndex.waitForSweep()
        // files[3] is analysed fresh and has no faces, so it ties with files[1] at 0.
        XCTAssertEqual(library.files, [files[2], files[0], files[1], files[3]])

        library.faceDetection = false
        XCTAssertEqual(library.sortOrder, .oldestFirst)
        XCTAssertEqual(library.files, files)
    }

    // MARK: - Shoot stats

    func testStatsLinesWithNoFolder() {
        XCTAssertEqual(library.statsLines(), ["No shoot active.", "Open a folder to start tracking."])
    }

    func testStatsLinesTrackRatedCount() async throws {
        try await seedRawFolder()
        var lines = library.statsLines()
        XCTAssertEqual(lines[0], "Folder:      \(root.lastPathComponent)")
        XCTAssertEqual(lines[2], "Rated:       0 / 4")
        XCTAssertEqual(lines[3], "To last rate: -")
        XCTAssertEqual(lines[4], "Avg/rate:    -")

        library.rate(4)
        lines = library.statsLines()
        XCTAssertEqual(lines[2], "Rated:       1 / 4")
        XCTAssertTrue(lines[3].hasPrefix("To last rate: "))
        XCTAssertTrue(lines[4].hasPrefix("Avg/rate:    "))

        // Rejecting counts as unrating.
        library.select(index: 0)
        library.toggleReject()
        XCTAssertEqual(library.statsLines()[2], "Rated:       0 / 4")
    }

    func testDurationFormatting() {
        XCTAssertEqual(Library.formatDuration(0), "0:00")
        XCTAssertEqual(Library.formatDuration(65.9), "1:05")
        XCTAssertEqual(Library.formatDuration(3600), "1:00:00")
        XCTAssertEqual(Library.formatDuration(3671), "1:01:11")
    }

    // MARK: - Review fixes

    /// Fix 1: the scheduler is armed when a scan lands, so the "Loading: N%" label and the
    /// background thumbnail sweep actually start.
    func testFinishScanArmsTheScheduler() async throws {
        try await seedRawFolder()
        XCTAssertEqual(library.scheduler.totalFileCount, 4)
        XCTAssertLessThan(library.scheduler.progressFraction, 1.0001)
    }

    /// Fix 2 / spec 01 §10: an empty scan changes nothing — not the folder, not the lists.
    func testEmptyScanLeavesThePreviousFolderIntact() async throws {
        try await seedRawFolder()
        library.rate(3)
        let ratedURL = library.files[0].url

        let empty = root.appendingPathComponent("empty-elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: empty.appendingPathComponent("notes.txt").path,
                                       contents: Data("x".utf8))

        try await openAndWait(empty)

        XCTAssertEqual(library.folder?.standardizedFileURL, root.standardizedFileURL)
        XCTAssertEqual(library.files.count, 4)
        XCTAssertEqual(library.viewMode, .raw)
        XCTAssertEqual(library.rating(for: ratedURL), 3)
        XCTAssertEqual(library.statsLines()[0], "Folder:      \(root.lastPathComponent)")
        XCTAssertFalse(library.recentFolders.contains(empty.standardizedFileURL))
    }

    /// Fix 3: a superseded scan never writes back over the newer one.
    func testSupersededScanDoesNotClobberTheNewerOne() async throws {
        for index in 0..<6 { touch(String(format: "IMG_%04d.cr3", index)) }
        let second = root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        for index in 0..<2 {
            FileManager.default.createFile(
                atPath: second.appendingPathComponent(String(format: "B_%04d.jpg", index)).path,
                contents: Data("x".utf8))
        }

        library.openFolder(root)
        try await openAndWait(second)

        XCTAssertEqual(library.folder?.standardizedFileURL, second.standardizedFileURL)
        XCTAssertEqual(library.viewMode, .jpeg)
        XCTAssertEqual(library.files.count, 2)
        XCTAssertFalse(library.isScanning)
        XCTAssertNil(library.scanProgressText)
    }

    /// Fix 6: the shoot timer belongs to the folder it was started for. Opening another folder
    /// persists it under the old key and starts fresh, so a quit mid-scan cannot mis-attribute.
    func testOpeningAnotherFolderResetsTheShootTimer() async throws {
        try await seedRawFolder()
        library.rate(5)
        XCTAssertEqual(library.shootRated, 1)

        let second = root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: second.appendingPathComponent("B.cr3").path,
                                       contents: Data("x".utf8))
        try await openAndWait(second)

        XCTAssertEqual(library.shootRated, 0)
        XCTAssertEqual(library.statsLines()[0], "Folder:      second")
        XCTAssertEqual(ShootStats.load(folder: root)?.ratedCount, 1)
    }

    /// Fix 7: re-rating the file that is already selected has to be observable, even though
    /// neither the index nor `ratings.count` moves.
    func testRatingsRevisionBumpsWhenTheValueChangesInPlace() async throws {
        try await seedRawFolder()
        library.jumpToLast()
        let before = library.ratingsRevision
        let index = library.index

        library.rate(4)           // last file: no auto-advance
        let afterFirst = library.ratingsRevision
        let countAfterFirst = library.ratings.count
        XCTAssertGreaterThan(afterFirst, before)

        library.rate(2)           // same file, same ratings.count, different value
        XCTAssertGreaterThan(library.ratingsRevision, afterFirst)
        XCTAssertEqual(library.ratings.count, countAfterFirst,
                       "the count cannot see this change — only the revision can")
        XCTAssertEqual(library.index, index)
        XCTAssertEqual(library.currentRating, 2)
    }

    /// Fix 11 / spec 01 §6: `Avg/rate:` is always present, `-` when nothing is rated.
    func testStatsAlwaysEmitAnAverageLine() async throws {
        try await seedRawFolder()
        library.rate(4)
        library.select(index: 0)
        library.rate(0)           // back to zero rated, but `lastRatingElapsed` is now set

        let lines = library.statsLines()
        XCTAssertEqual(lines.count, 5)
        XCTAssertEqual(lines[2], "Rated:       0 / 4")
        XCTAssertTrue(lines[3].hasPrefix("To last rate: "))
        XCTAssertEqual(lines[4], "Avg/rate:    -")
    }

    // MARK: - Scenes

    /// Two scenes on disk: three frames a second apart, then two more five minutes later.
    private func seedSceneFolder() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for (index, offset) in [0.0, 1, 2, 300, 301].enumerated() {
            let url = touch(String(format: "IMG_%04d.cr3", index))
            let date = start.addingTimeInterval(offset)
            try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
        }
        try await openAndWait(root)
    }

    func testSceneGroupingTogglesAndPersists() async throws {
        try await seedSceneFolder()
        XCTAssertNil(library.scenes)
        library.toggleScenes()
        XCTAssertEqual(library.scenes?.starts, [0, 3])
        XCTAssertEqual(library.positionText, "1/5  ·  Scene 1/2")
        XCTAssertEqual(library.snackbar?.text, "2 scenes")

        let second = Library(preferences: Preferences(defaults: defaults),
                             recents: RecentFolders(defaults: defaults))
        XCTAssertTrue(second.groupScenes)

        library.toggleScenes()
        XCTAssertNil(library.scenes)
        XCTAssertEqual(library.positionText, "1/5")
    }

    func testNavigateSceneJumpsBetweenSceneStarts() async throws {
        try await seedSceneFolder()
        library.navigateScene(by: 1)
        XCTAssertEqual(library.index, 0, "no scenes while grouping is off")

        library.toggleScenes()
        library.navigateScene(by: 1)
        XCTAssertEqual(library.index, 3)
        library.navigateScene(by: 1)
        XCTAssertEqual(library.index, 3, "no scene after the last")
        library.navigate(by: 1)
        library.navigateScene(by: -1)
        XCTAssertEqual(library.index, 3, "back goes to the start of the current scene first")
        library.navigateScene(by: -1)
        XCTAssertEqual(library.index, 0)
    }

    /// Scenes [0, 3] on one day: the grid stays one block of 4 columns, so file 4 sits
    /// under file 0, not under file 1 as it would with a scene row.
    func testGridRowsIgnoreScenes() async throws {
        try await seedSceneFolder()
        library.toggleScenes()
        XCTAssertEqual(library.scenes?.starts, [0, 3])
        library.gridColumns = 4
        library.select(index: 4)
        library.gridMove(dx: 0, dy: -1)
        XCTAssertEqual(library.index, 0)
    }

    func testScenesStepAsideForBestFaces() async throws {
        try await seedSceneFolder()
        library.toggleScenes()
        library.setSortOrder(.bestFaces)
        XCTAssertNil(library.scenes)
        library.toggleScenes()
        XCTAssertTrue(library.groupScenes, "the toggle is refused, not flipped")
        XCTAssertEqual(library.snackbar?.text, "Scenes need Oldest First or Newest First")
        library.setSortOrder(.oldestFirst)
        XCTAssertEqual(library.scenes?.starts, [0, 3])
    }

    // MARK: - Duel

    /// Scenes on disk with the given frame counts: frames a second apart, scenes 5 min apart.
    private func seedScenes(_ sizes: [Int]) async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var index = 0
        for (scene, size) in sizes.enumerated() {
            for frame in 0..<size {
                let url = touch(String(format: "IMG_%04d.cr3", index))
                let date = start.addingTimeInterval(Double(scene * 300 + frame))
                try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
                index += 1
            }
        }
        try await openAndWait(root)
    }

    private var duelSlots: [Int]? { library.duel.map { [$0.left, $0.right] } }
    private var ratingsByIndex: [Int] { library.files.map { library.rating(for: $0.url) } }

    func testDuelWinnerStaysAndTheSceneWinnerGetsTwoStars() async throws {
        try await seedScenes([3, 2])
        library.toggleDuel()
        XCTAssertEqual(library.displayMode, .duel)
        XCTAssertTrue(library.groupScenes, "the duel turns scene grouping on")
        XCTAssertEqual(duelSlots, [0, 1])
        XCTAssertEqual(library.positionText, "2/5  ·  Scene 1/2  ·  Duel 1/2")

        library.decideDuel(.right)          // 1 beats 0, 2 takes the left slot
        XCTAssertEqual(duelSlots, [2, 1])
        XCTAssertEqual(library.index, 2, "the new frame is current")

        library.decideDuel(.right)          // 1 wins scene 1
        XCTAssertEqual(ratingsByIndex, [0, 2, 0, 0, 0])
        XCTAssertEqual(duelSlots, [3, 4])

        library.decideDuel(.both)           // both of scene 2 are keepers, and that was the last scene
        XCTAssertEqual(ratingsByIndex, [0, 2, 0, 2, 2])
        XCTAssertNil(library.duel)
        XCTAssertEqual(library.displayMode, .single)
        XCTAssertEqual(library.snackbar?.text, "All scenes compared")
    }

    func testKeepBothPromotesBothAndBringsTheNextFrame() async throws {
        try await seedScenes([3])
        library.toggleDuel()
        library.decideDuel(.both)
        XCTAssertEqual(ratingsByIndex, [2, 2, 0])
        XCTAssertEqual(duelSlots, [0, 2])
        library.decideDuel(.right)
        XCTAssertEqual(ratingsByIndex, [2, 2, 2])
    }

    func testWinnersAreNeverLowered() async throws {
        try await seedScenes([2])
        library.select(index: 1)
        library.rate(4)
        library.toggleDuel()
        library.decideDuel(.right)
        XCTAssertEqual(library.rating(for: library.files[1].url), 4)
    }

    func testUndoRestoresTheDuelAndItsRatings() async throws {
        try await seedScenes([2, 2])
        library.toggleDuel()
        library.decideDuel(.left)           // 0 wins scene 1, scene 2 starts
        XCTAssertEqual(duelSlots, [2, 3])
        library.undoDuel()
        XCTAssertEqual(duelSlots, [0, 1])
        XCTAssertEqual(ratingsByIndex, [0, 0, 0, 0])
        XCTAssertEqual(library.index, 1)
        library.undoDuel()
        XCTAssertEqual(duelSlots, [0, 1], "nothing left to undo")
    }

    func testDuelSkipsScenesWithOneFrame() async throws {
        try await seedScenes([1, 2, 1, 2])
        library.toggleDuel()
        XCTAssertEqual(duelSlots, [1, 2], "starts at the first scene with two frames")
        library.decideDuel(.left)
        XCTAssertEqual(duelSlots, [4, 5])
    }

    func testDuelNeedsAScenesWithTwoFrames() async throws {
        try await seedScenes([1, 1])
        library.toggleDuel()
        XCTAssertEqual(library.displayMode, .single)
        XCTAssertEqual(library.snackbar?.text, "No scene with two frames to compare")
    }

    func testDuelEndsOnFilterChangeAndRefusesCompare() async throws {
        try await seedScenes([3])
        library.toggleDuel()
        library.toggleCompare()
        XCTAssertFalse(library.isCompareActive)
        await library.setRatingFilter(1)
        XCTAssertNil(library.duel)
        XCTAssertEqual(library.displayMode, .single)
    }

    // MARK: - Grid size (mac app addition)

    func testGridCellSizeIsClampedAndPersisted() {
        XCTAssertEqual(library.gridCellSize, GridLayout.cell)
        library.setGridCellSize(10)
        XCTAssertEqual(library.gridCellSize, Library.gridCellSizeRange.lowerBound)
        library.setGridCellSize(320)
        XCTAssertEqual(makeLibrary().gridCellSize, 320)
        library.setGridCellSize(9999)
        XCTAssertEqual(makeLibrary().gridCellSize, Library.gridCellSizeRange.upperBound)
    }

    // MARK: - Unviewed (mac app addition)

    private func makeLibrary() -> Library {
        Library(preferences: Preferences(defaults: defaults),
                recents: RecentFolders(defaults: defaults),
                summaryStore: summaryStore,
                viewedStore: viewedStore)
    }

    func testUnviewedHidesFilesViewedInAnEarlierSession() async throws {
        try await seedRawFolder()
        library.select(index: 1)
        library.closeFolder()

        library = makeLibrary()
        try await openAndWait(root)
        // Opening shows IMG_0000 again, but that only counts from the next session on.
        library.toggleUnviewed()
        XCTAssertTrue(library.unviewedOnly)
        XCTAssertEqual(library.files.map(\.name), ["IMG_0002.cr3", "IMG_0003.cr3"])
        XCTAssertEqual(library.unviewedCount, 2)
        XCTAssertEqual(library.positionText, "1/2  (unviewed)")
        XCTAssertEqual(library.filterBadgeText, "Unviewed · 2/4")

        library.toggleUnviewed()
        XCTAssertEqual(library.files.count, 4)
    }

    func testFilesViewedThisSessionStayInTheUnviewedList() async throws {
        try await seedRawFolder()
        library.toggleUnviewed()
        XCTAssertEqual(library.files.count, 4)
        library.navigate(by: 1)
        library.navigate(by: 1)
        // Re-filtering uses the views from before this session.
        library.toggleUnviewed()
        library.toggleUnviewed()
        XCTAssertEqual(library.files.count, 4)

        library.closeFolder()
        library = makeLibrary()
        try await openAndWait(root)
        library.toggleUnviewed()
        XCTAssertEqual(library.files.map(\.name), ["IMG_0003.cr3"])
    }

    func testGridCellsDoNotCountAsViewed() async throws {
        try await seedRawFolder()
        library.toggleGrid()
        library.gridMove(dx: 1, dy: 0)
        library.click(index: 2, modifiers: [])
        library.closeFolder()

        library = makeLibrary()
        try await openAndWait(root)
        library.toggleUnviewed()
        // Only the first file, shown large at open, was viewed.
        XCTAssertEqual(library.files.count, 3)
    }

    // MARK: - Days

    /// Two days on disk: three frames on the first (the last one five hours later), two on the next.
    private func seedTwoDayFolder() async throws {
        let calendar = Calendar.current
        let first = calendar.date(from: DateComponents(year: 2026, month: 11, day: 4, hour: 10))!
        let second = calendar.date(from: DateComponents(year: 2026, month: 11, day: 5, hour: 9))!
        let dates = [first, first.addingTimeInterval(1), first.addingTimeInterval(5 * 3600),
                     second, second.addingTimeInterval(1)]
        for (index, date) in dates.enumerated() {
            let url = touch(String(format: "IMG_%04d.cr3", index))
            try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
        }
        try await openAndWait(root)
    }

    func testGridGroupsByDayEvenWithScenesOn() async throws {
        try await seedTwoDayFolder()
        XCTAssertEqual(library.days?.starts, [0, 3])
        XCTAssertEqual(library.dayList.map(\.count), [3, 2])
        XCTAssertEqual(library.state.gridGroups.starts, [0, 3])
        library.toggleScenes()
        XCTAssertEqual(library.scenes?.starts, [0, 2, 3])
        XCTAssertEqual(library.state.gridGroups.starts, [0, 3])
    }

    func testNavigateDayJumpsBetweenDayStarts() async throws {
        try await seedTwoDayFolder()
        library.navigateDay(by: 1)
        XCTAssertEqual(library.index, 3)
        XCTAssertEqual(library.currentDay, 1)
        XCTAssertEqual(library.dayJumpRevision, 1)
        library.navigateDay(by: 1)
        XCTAssertEqual(library.index, 3, "no day after the last")
        library.select(index: 4)
        library.navigateDay(by: -1)
        XCTAssertEqual(library.index, 3, "back from mid-day goes to its start first")
        library.navigateDay(by: -1)
        XCTAssertEqual(library.index, 0)
        library.jumpToDay(1)
        XCTAssertEqual(library.index, 3)
    }

    func testShowGridSwitchesTheDisplay() async throws {
        try await seedTwoDayFolder()
        library.showGrid(true)
        XCTAssertEqual(library.displayMode, .grid)
        library.showGrid(true)
        XCTAssertEqual(library.displayMode, .grid)
        library.showGrid(false)
        XCTAssertEqual(library.displayMode, .single)
    }

    // MARK: - Resume

    func testReopeningAFolderStartsWhereTheLastVisitEnded() async throws {
        try await seedRawFolder()
        library.select(index: 2)
        library.closeFolder()

        library = makeLibrary()
        try await openAndWait(root)
        XCTAssertEqual(library.currentFile?.name, "IMG_0002.cr3")
        XCTAssertEqual(library.index, 2)
    }

    func testResumeRestoresTheModeAndFallsBackWhenTheFileIsGone() async throws {
        touch("IMG_0000.cr3")
        touch("IMG_0001.jpg")
        let photo = touch("IMG_0002.jpg")
        try await openAndWait(root)
        library.switchViewMode(.jpeg, toggle: true)
        library.navigate(by: 1)
        library.closeFolder()

        library = makeLibrary()
        try await openAndWait(root)
        XCTAssertEqual(library.viewMode, .jpeg)
        XCTAssertEqual(library.currentFile?.name, "IMG_0002.jpg")
        library.closeFolder()

        try FileManager.default.removeItem(at: photo)
        library = makeLibrary()
        try await openAndWait(root)
        XCTAssertEqual(library.viewMode, .raw)
        XCTAssertEqual(library.index, 0)
    }

    func testViewedStoreReadsTheFirstBuildsPlainList() throws {
        let store = ViewedStore(directory: root.appendingPathComponent("legacy-viewed", isDirectory: true))
        let folder = root.appendingPathComponent("shoot", isDirectory: true)
        AppPaths.ensureDirectory(store.directory)
        try JSONEncoder().encode(["a.raf", "sub/b.raf"]).write(to: store.file(for: folder))
        let entry = store.load(folder: folder)
        XCTAssertEqual(entry.viewed, [ViewedStore.key(folder.appendingPathComponent("a.raf")),
                                      ViewedStore.key(folder.appendingPathComponent("sub/b.raf"))])
        XCTAssertNil(entry.last)

        store.save(ViewedStore.Entry(viewed: entry.viewed, last: ViewedStore.key(folder.appendingPathComponent("a.raf")),
                                     mode: .jpeg), folder: folder)
        XCTAssertEqual(store.load(folder: folder).mode, .jpeg)
        XCTAssertEqual(store.load(folder: folder).last, ViewedStore.key(folder.appendingPathComponent("a.raf")))
    }
}
