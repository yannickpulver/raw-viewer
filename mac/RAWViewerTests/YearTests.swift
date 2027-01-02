import XCTest
@testable import RAWViewer

final class YearGeometryTests: XCTestCase {
    private func section(_ range: Range<Int>, month: String? = nil) -> YearSection {
        YearSection(monthTitle: month, dayTitle: "Day", month: "2026-01", range: range)
    }

    func testRowsFillTheWidthAndTheLastOneKeepsItsHeight() {
        let geometry = YearGeometry(aspects: Array(repeating: 1.5, count: 10), sections: [section(0..<10)], width: 1000, rowHeight: 150)
        XCTAssertEqual(geometry.frames.count, 10)
        for row in geometry.rows.dropLast() {
            XCTAssertEqual(geometry.frames[row.range.upperBound - 1].maxX, 1000 - YearGeometry.margin, accuracy: 0.01)
            XCTAssertLessThanOrEqual(row.height, 150)
        }
        XCTAssertLessThanOrEqual(geometry.rows.last!.height, 150)
        XCTAssertEqual(geometry.rows.map(\.range).flatMap { $0 }, Array(0..<10))
    }

    func testEveryItemIsFoundAtItsPlace() {
        let aspects = (0..<500).map { $0 % 3 == 0 ? 0.67 : 1.5 }
        let geometry = YearGeometry(aspects: aspects, sections: [section(0..<1, month: "January"), section(1..<200), section(200..<500)],
                                    width: 1300, rowHeight: 120)
        for item in 0..<500 {
            let frame = geometry.frames[item]
            XCTAssertEqual(geometry.item(at: CGPoint(x: frame.midX, y: frame.midY)), item)
            XCTAssertTrue(geometry.items(from: frame.minY, to: frame.maxY).contains(item))
        }
        XCTAssertNil(geometry.item(at: CGPoint(x: 1, y: 1)))
    }

    func testDownAndUpStayInTheColumn() {
        let geometry = YearGeometry(aspects: Array(repeating: 1, count: 40), sections: [section(0..<40)], width: 1028, rowHeight: 100)
        let below = geometry.item(from: 4, rows: 1)
        XCTAssertEqual(geometry.frames[below].midX, geometry.frames[4].midX, accuracy: 1)
        XCTAssertEqual(geometry.item(from: below, rows: -1), 4)
        XCTAssertEqual(geometry.item(from: 4, rows: -1), 4)
    }

    func testAWholeYearIsLaidOutFast() {
        let aspects = (0..<40_000).map { $0 % 2 == 0 ? 0.67 : 1.5 }
        let sections = stride(from: 0, to: 40_000, by: 200).map { section($0..<$0 + 200) }
        let start = Date()
        let geometry = YearGeometry(aspects: aspects, sections: sections, width: 1400, rowHeight: 60)
        XCTAssertEqual(geometry.frames.count, 40_000)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
    }
}

final class YearCatalogTests: XCTestCase {
    private func row(_ id: Int, master: Int? = nil, name: Any = "XT5Y1", ext: String = "RAF",
                     capture: String = "2026-04-06T10:38:36.120", stars: Any? = nil, edited: Any? = -1.0) -> [Any?] {
        [id, master, "/Volumes/NAS/2026.04.06 - Walk/", name, ext, capture, stars, edited]
    }

    func testAVirtualCopyCountsForItsOriginal() {
        let result = YearCatalog.merge([row(1), row(2, master: 1, stars: 2.0, edited: 1.0)], previews: [1: 1.5])
        XCTAssertEqual(result.photos.map(\.id), [1])
        XCTAssertEqual(result.photos.first?.stars, 2)
        XCTAssertEqual(result.photos.first?.edited, true)
        XCTAssertEqual(result.photos.first?.preview, 2)
        XCTAssertEqual(result.photos.first?.mark.key, "XT5Y1.RAF@2026-04-06T10:38:36")
    }

    func testTheSamePhotoImportedTwiceAppearsOnceWithItsPreview() {
        let result = YearCatalog.merge([row(1, stars: 3), row(2, edited: 1)], previews: [2: 0.67])
        XCTAssertEqual(result.photos.map(\.id), [2])
        XCTAssertEqual(result.photos.first?.stars, 3)
        XCTAssertEqual(result.photos.first?.edited, true)
        XCTAssertTrue(result.missing.isEmpty)
    }

    func testVideosAreLeftOutAndMissingPreviewsCounted() {
        let result = YearCatalog.merge([row(1, name: 42), row(2, name: "B"), row(3, name: "C", ext: "MOV")], previews: [1: 1.5])
        XCTAssertEqual(result.photos.map(\.name), ["42.RAF"])
        XCTAssertEqual(result.missing.map(\.name), ["B.RAF"])
    }
}

final class YearCatalogFolderTests: XCTestCase {
    func testTheShootIsTheInnermostDatedFolder() {
        let nested = YearCatalog.shoot("/Volumes/NAS/Photos/2026/Work/2026.10.01 - Wedding/X-T5/")
        XCTAssertEqual(nested.path, "/Volumes/NAS/Photos/2026/Work/2026.10.01 - Wedding")
        XCTAssertEqual(nested.name, "2026.10.01 - Wedding")
        XCTAssertEqual(nested.group, "/Volumes/NAS/Photos/2026/Work")
        XCTAssertEqual(YearCatalog.shoot("/Volumes/G/2026/26.08 Spain/Canon/").name, "26.08 Spain")
        XCTAssertEqual(YearCatalog.shoot("/Users/me/Pictures/2026/").name, "2026")
        XCTAssertEqual(YearCatalog.shoot("/V/2025/2025.06.29 - Iceland/MAVIC/PANORAMA/001_0123/").name, "2025.06.29 - Iceland")
        XCTAssertEqual(YearCatalog.shoot("/V/24:07:16 Germany/Photos/").name, "24:07:16 Germany")
        XCTAssertEqual(YearCatalog.shoot("/V/2026.02 - X100/").name, "2026.02 - X100")
    }

    func testTheCoverIsTheBestRatedWidePhotoWithAPreview() {
        let previews = [1: 1.5, 2: 0.67, 3: 1.5, 4: 3.2]
        XCTAssertEqual(YearCatalog.cover([9, 2, 4, 1, 3], previews: previews), 1)
        XCTAssertEqual(YearCatalog.cover([], previews: previews), 3)
        XCTAssertEqual(YearCatalog.cover([], previews: [2: 0.67]), 2)
        XCTAssertNil(YearCatalog.cover([9], previews: [:]))
    }

    func testAFolderNameIsSplitIntoNameAndDate() {
        func title(_ name: String) -> (name: String, date: Date?) { RecentFolders.title(of: URL(fileURLWithPath: "/x/\(name)")) }
        XCTAssertEqual(title("2026.12.27 - Birds").name, "Birds")
        XCTAssertEqual(title("2026.12.27 - Birds").date.map { Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: $0) },
                       DateComponents(year: 2026, month: 12, day: 27))
        XCTAssertEqual(title("20200627 - Wedding").name, "Wedding")
        for whole in ["Birds", "2026.12.27", "2026.13.40 - Odd", "2026 - Best of"] {
            XCTAssertEqual(title(whole).name, whole)
            XCTAssertNil(title(whole).date)
        }
    }

    func testAYearComesFromTheCatalogWithMostOfIt() {
        func year(_ name: String, _ catalog: String, _ count: Int) -> YearCatalog.Year { .init(name: name, catalog: URL(fileURLWithPath: catalog), count: count) }
        let years = YearCatalog.largest([year("2026", "/a", 8000), year("2026", "/b", 46000), year("2025", "/a", 49000), year("1904", "/a", 400), year("2021", "/b", 3)])
        XCTAssertEqual(years.map(\.name), ["2026", "2025"])
        XCTAssertEqual(years.map(\.catalog.path), ["/b", "/a"])
    }
}

final class YearBuilderTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("year-builder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("2026.01.02 - Walk"), withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func photo(_ id: Int, folder: String = "/Volumes/A/2026.01.02 - Walk/", edited: Bool = false) -> YearPhoto {
        YearPhoto(id: id, name: "P\(id).jpg", folder: folder, capture: "2026-01-02T10:00:0\(id)", stars: 0, edited: edited)
    }

    private func entry(_ digest: String) -> LightroomPreviews.Entry { .init(uuid: "ABCDE", digest: digest, orientation: "AB") }

    private func plan(_ photos: [YearPhoto], stored: [Int: YearPreviews.Entry] = [:], lightroom: [Int: LightroomPreviews.Entry] = [:],
                      connected: Bool = true) -> (todo: [Int], offline: Int) {
        let shoots = YearBuilder.plan(photos, stored: stored, lightroom: lightroom, isConnected: { _ in connected })
        return (shoots.flatMap(\.todo).map(\.id), shoots.reduce(0) { $0 + $1.offline })
    }

    func testOnlyWhatIsMissingOrChangedIsMade() {
        func stored(_ digest: String, _ source: YearPreviews.Entry.Source = .lightroom) -> [Int: YearPreviews.Entry] {
            [1: .init(version: "1-\(digest)-False", width: 1000, height: 667, source: source)]
        }
        XCTAssertEqual(plan([photo(1)]).todo, [1])
        XCTAssertEqual(plan([photo(1)], stored: stored("a"), lightroom: [1: entry("a")]).todo, [])
        XCTAssertEqual(plan([photo(1)], stored: stored("a"), lightroom: [1: entry("b")]).todo, [1])
        XCTAssertEqual(plan([photo(1)], stored: stored("a")).todo, [], "Lightroom's previews were deleted: ours stays")
        XCTAssertEqual(plan([photo(1)], stored: stored("a", .small), lightroom: [1: entry("a")]).todo, [1])
        XCTAssertEqual(plan([photo(1)], stored: stored("a", .tiny), lightroom: [1: entry("a")]).todo, [])
        XCTAssertEqual(plan([photo(1)], stored: stored("a", .small), lightroom: [1: entry("a")], connected: false).todo, [])
    }

    func testAMissingDriveIsCountedUnlessLightroomHasThePhoto() {
        let result = plan([photo(1), photo(2)], lightroom: [2: entry("a")], connected: false)
        XCTAssertEqual(result.todo, [2])
        XCTAssertEqual(result.offline, 1)
        XCTAssertEqual(YearBuilder.drive("/Volumes/SSD-1/2026/"), "/Volumes/SSD-1")
        XCTAssertEqual(YearBuilder.drive("/Users/me/"), "/")
    }

    func testAShootFollowsItsFolderUnlessChosenItself() {
        XCTAssertTrue(YearBuilder.isChosen(shoot: "/w/a", group: "/w", choices: [:]))
        XCTAssertFalse(YearBuilder.isChosen(shoot: "/w/a", group: "/w", choices: ["/w": false]))
        XCTAssertTrue(YearBuilder.isChosen(shoot: "/w/a", group: "/w", choices: ["/w": false, "/w/a": true]))
    }

    private func image(_ width: Int, _ height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        return context.makeImage()!
    }

    @MainActor
    func testPreviewsAreMadeFromTheOriginalsAndReadBack() async throws {
        let folder = root.appendingPathComponent("2026.01.02 - Walk").path + "/"
        let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: folder + "P1.jpg") as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image(1800, 1200), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let previews = YearPreviews(year: "2026", root: root.appendingPathComponent("previews"))
        let builder = YearBuilder(year: "2026")
        await builder.build([photo(1, folder: folder), photo(2, folder: folder)], previews: previews,
                            lightroom: LightroomPreviews(catalog: root.appendingPathComponent("none.lrcat")))
        XCTAssertEqual(builder.done, 2)
        XCTAssertEqual(builder.failed, 1, "P2 has no file")
        XCTAssertEqual(previews.entries(), [1: .init(version: "1--False", width: 1000, height: 667, source: .original)])
        XCTAssertEqual(previews.image(1)?.width, 1000)
        XCTAssertEqual(previews.thumbnail(1, edge: 400)?.width, 400)
        XCTAssertEqual(previews.thumbnail(1, edge: 160)?.width, 160)
        XCTAssertEqual(YearPreviews.years(in: root.appendingPathComponent("previews")), ["2026"])
    }

    func testLightroomPreviewsAreTurnedUpright() throws {
        // Red is on the left; a quarter turn counter-clockwise puts left at the bottom.
        let turned = try XCTUnwrap(LightroomPreviews.turn(image(60, 40), "DA"))
        XCTAssertEqual([turned.width, turned.height], [40, 60])
        func red(_ image: CGImage, _ x: Int, _ y: Int) -> Bool {
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
            return pixel[0] > 128
        }
        XCTAssertTrue(red(turned, 20, 55))
        XCTAssertFalse(red(turned, 20, 5))
        XCTAssertTrue(red(try XCTUnwrap(LightroomPreviews.turn(image(60, 40), "BC")), 20, 5))
        XCTAssertTrue(red(try XCTUnwrap(LightroomPreviews.turn(image(60, 40), "CD")), 55, 20))
    }
}

final class YearThumbsTests: XCTestCase {
    @MainActor
    func testSmallCellsTakeSmallImagesThatAllFitInMemory() {
        XCTAssertEqual(YearThumbs.edge(rowHeight: 40, scale: 2), 160)
        XCTAssertEqual(YearThumbs.edge(rowHeight: 90, scale: 2), 256)
        XCTAssertEqual(YearThumbs.edge(rowHeight: 340, scale: 2), 400)
        // A full 6K screen of cells, at every size.
        for height in stride(from: YearModel.rowHeights.lowerBound, through: YearModel.rowHeights.upperBound, by: 10) {
            let cells = Int(3008 / (height * 1.2) * 1692 / height)
            XCTAssertGreaterThan(YearThumbs.capacity(edge: YearThumbs.edge(rowHeight: height, scale: 2)), cells, "row height \(height)")
        }
    }
}

@MainActor
final class YearModelTests: XCTestCase {
    private var root: URL!
    private var marks: LightroomMarks!
    private var year: YearModel!
    private var outcomes: [Bool] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("year-tests-\(UUID().uuidString)", isDirectory: true)
        marks = LightroomMarks(file: root.appendingPathComponent("lightroom-marks.tsv"))
        outcomes = []
        year = YearModel(year: "test", previews: YearPreviews(year: "2026", root: root), marks: marks) { [unowned self] _, marked in outcomes.append(marked) }
        UserDefaults.standard.removeObject(forKey: "yearPosition-test")
        year.show([photo(1, "2026-01-02T10:00:00", stars: 2), photo(2, "2026-01-02T10:00:01", edited: true),
                   photo(3, "2026-01-05T10:00:00"), photo(4, "2026-03-01T10:00:00", stars: 1)])
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "yearPosition-test")
        try? FileManager.default.removeItem(at: root)
    }

    private func photo(_ id: Int, _ capture: String, stars: Int = 0, edited: Bool = false) -> YearPhoto {
        YearPhoto(id: id, name: "P\(id).RAF", folder: "/Volumes/X/2026.01.02 - Walk/X-T5/", capture: capture, stars: stars, edited: edited)
    }

    func testDaysThenMonthsWhileFiltered() {
        XCTAssertEqual(year.sections.map(\.range), [0..<2, 2..<3, 3..<4])
        XCTAssertEqual(year.sections.map { $0.monthTitle != nil }, [true, false, true])
        XCTAssertTrue(year.sections[0].detail.hasPrefix("2026.01.02 - Walk"))
        XCTAssertEqual(year.months.map(\.count), [3, 1])
        year.editFilter = .notEdited
        XCTAssertEqual(year.shown, [0, 2, 3])
        XCTAssertEqual(year.sections.map(\.range), [0..<2, 2..<3])
        XCTAssertNil(year.sections[0].dayTitle)
        year.starFilter = .atLeast(2)
        XCTAssertEqual(year.shown, [0])
        year.starFilter = .none
        XCTAssertEqual(year.shown, [2])
    }

    func testTheCurrentPhotoSurvivesAFilter() {
        year.select(3)
        year.starFilter = .atLeast(1)
        XCTAssertEqual(year.currentPhoto?.id, 4)
        year.starFilter = .all
        XCTAssertEqual(year.currentPhoto?.id, 4)
        year.starFilter = .atLeast(4)
        XCTAssertNil(year.currentPhoto)
        XCTAssertFalse(year.handleKey(keyCode: 0, characters: "x", bare: true))
        year.toggleMark()
        XCTAssertTrue(marks.all.isEmpty)
    }

    func testPMarksInTheSharedListAndKeepsWhatOthersWrote() throws {
        XCTAssertTrue(year.handleKey(keyCode: 35, characters: "p", bare: true))
        XCTAssertEqual(marks.all.map(\.key), ["P1.RAF@2026-01-02T10:00:00"])
        // Another program adds a line while this one runs.
        let text = try String(contentsOf: marks.file, encoding: .utf8) + "OTHER.RAF\t2026-02-02T00:00:00\t/x/OTHER.RAF\n"
        try text.write(to: marks.file, atomically: true, encoding: .utf8)
        year.move(by: 1)
        year.toggleMark()
        XCTAssertEqual(Set(marks.all.map(\.name)), ["P1.RAF", "P2.RAF", "OTHER.RAF"])
        year.toggleMark()
        XCTAssertEqual(Set(marks.all.map(\.name)), ["P1.RAF", "OTHER.RAF"])
        XCTAssertEqual(outcomes, [true, true, false])
        year.markedOnly = true
        XCTAssertEqual(year.shown, [0])
    }

    func testAReloadKeepsTheCurrentPhotoAndDoesNotScroll() async {
        year.select(2)
        let request = year.scrollRequest
        await year.reload(replaced: false)
        XCTAssertNotNil(year.failure, "no catalog in this test")
        year.show([photo(9, "2026-01-01T10:00:00"), photo(3, "2026-01-05T10:00:00")])
        XCTAssertEqual(year.currentPhoto?.id, 3)
        XCTAssertEqual(year.scrollRequest, request)
        XCTAssertEqual(year.keptRevision, year.shownRevision)
    }

    func testTheWallShowsItsPhotosAgainWhenTheScreenChanges() {
        year.geometry = YearGeometry(aspects: Array(repeating: 1.5, count: 4), sections: year.sections, width: 1000, rowHeight: 150)
        let canvas = YearCanvas(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
        canvas.year = year
        canvas.show(0..<4, sections: 0..<3, fresh: true)
        XCTAssertEqual(canvas.photosOnScreen, 4)
        canvas.viewDidChangeBackingProperties()
        XCTAssertEqual(canvas.photosOnScreen, 4)
        canvas.show(2..<4, sections: 1..<3, fresh: false)
        XCTAssertEqual(canvas.photosOnScreen, 2)
    }

    func testCommandKeysAreNotTaken() {
        XCTAssertFalse(year.handleKey(keyCode: 35, characters: "p", bare: false))
        XCTAssertTrue(marks.all.isEmpty)
    }
}
