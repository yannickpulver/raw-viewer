import AppKit
import Observation

/// One year of the Lightroom catalog on screen. Separate from `Library`, which needs every file to
/// be reachable (sidecars, viewed state, moving). Here stars and edits are Lightroom's and read
/// only; the one thing that can change is the `P` mark.
@MainActor
@Observable
final class YearModel {
    enum StarFilter: Hashable { case all, none, atLeast(Int) }
    enum EditFilter: Hashable { case all, edited, notEdited }

    struct Month: Identifiable, Equatable { let id: String; let title: String; let count: Int }
    /// Asks the wall to scroll. `token` makes two requests for the same place differ.
    struct ScrollRequest: Equatable {
        enum Target: Equatable { case item(Int), centre(Int), section(Int) }
        var target: Target
        var token: Int
    }

    let year: String
    private(set) var isLoading = true
    private(set) var failure: String?
    private(set) var photos: [YearPhoto] = []
    /// Photos without a stored preview, and how many of them are in folders not left out.
    private(set) var missing: [YearPhoto] = []
    private(set) var missingCount = 0
    private(set) var catalog: URL?
    /// The sheet to choose what gets previews.
    var choosesPreviews = false
    /// The `shownRevision` that came from a reload: what is on screen stays there.
    @ObservationIgnored private(set) var keptRevision = -1
    @ObservationIgnored private var keepsPlace = false
    private(set) var months: [Month] = []

    /// Indices into `photos` that pass the filters, and how they are grouped.
    private(set) var shown: [Int] = []
    private(set) var sections: [YearSection] = []
    /// Changes whenever `shown` does.
    private(set) var shownRevision = 0
    /// Changes when a badge or the current photo does.
    private(set) var paintRevision = 0
    /// Position in `shown`.
    private(set) var current = 0
    private(set) var marked: Set<Int> = []
    private(set) var isLarge = false
    private(set) var largeImage: CGImage?
    private(set) var scrollRequest: ScrollRequest?
    var visibleMonth = ""

    var starFilter = StarFilter.all { didSet { if oldValue != starFilter { applyFilters() } } }
    var editFilter = EditFilter.all { didSet { if oldValue != editFilter { applyFilters() } } }
    var markedOnly = false { didSet { if oldValue != markedOnly { applyFilters() } } }
    var rowHeight: Double { didSet { UserDefaults.standard.set(rowHeight, forKey: Self.rowHeightKey) } }
    static let rowHeights = 40.0...340.0
    private static let rowHeightKey = "yearRowHeight"
    /// With a filter on, a day often has one photo left: then photos flow together per month.
    private static let flowLimit = 8000

    @ObservationIgnored let thumbs: YearThumbs
    /// The wall's layout, set by the view: up and down need it.
    @ObservationIgnored var geometry = YearGeometry()
    @ObservationIgnored private let previews: YearPreviews
    @ObservationIgnored private let marks: LightroomMarks
    @ObservationIgnored private let onMarked: (Bool, Bool) -> Void
    @ObservationIgnored private var largeToken = 0
    private var positionKey: String { "yearPosition-\(year)" }

    /// - Parameter onMarked: called after a `P` with (saved, now marked).
    init(year: String, previews: YearPreviews? = nil, marks: LightroomMarks = .shared,
         onMarked: @escaping (Bool, Bool) -> Void = { _, _ in }) {
        self.year = year
        let previews = previews ?? YearPreviews(year: year)
        self.previews = previews
        self.thumbs = YearThumbs(previews: previews)
        self.marks = marks
        self.onMarked = onMarked
        let height = UserDefaults.standard.double(forKey: Self.rowHeightKey)
        rowHeight = Self.rowHeights.contains(height) ? height : 150
    }

    func load(catalog: URL?) async {
        guard let catalog else {
            failure = "No Lightroom catalog found"
            isLoading = false
            return
        }
        self.catalog = catalog
        let year = year, previews = previews
        let result = await Task.detached(priority: .userInitiated) {
            Result { try YearCatalog.photos(in: catalog, year: year, previews: previews.aspects()) }
        }.value
        switch result {
        case .success(let loaded): show(loaded.photos, missing: loaded.missing)
        case .failure(let error): failure = "Could not read \(LightroomCatalog.name(catalog)): \(error)"
        }
        isLoading = false
    }

    /// After new previews were made. Stays where it is.
    /// - Parameter replaced: previews that were on screen may look different now.
    func reload(replaced: Bool) async {
        keepsPlace = !photos.isEmpty
        if replaced { thumbs.forget() }
        await load(catalog: catalog)
    }

    func countMissing() {
        let choices = YearBuilder.choices()
        missingCount = Dictionary(grouping: missing, by: \.folder).reduce(0) { count, folder in
            let shoot = YearCatalog.shoot(folder.key)
            return count + (YearBuilder.isChosen(shoot: shoot.path, group: shoot.group, choices: choices) ? folder.value.count : 0)
        }
    }

    func show(_ photos: [YearPhoto], missing: [YearPhoto] = []) {
        let wanted = keepsPlace ? currentPhoto?.id : UserDefaults.standard.integer(forKey: positionKey)
        self.photos = photos
        self.missing = missing
        countMissing()
        var counts: [(String, Int)] = []
        for photo in photos {
            if counts.last?.0 == String(photo.month) { counts[counts.count - 1].1 += 1 } else { counts.append((String(photo.month), 1)) }
        }
        months = counts.map { Month(id: $0.0, title: Self.monthName($0.0, short: true), count: $0.1) }
        reloadMarks()
        applyFilters(keeping: photos.firstIndex { $0.id == wanted } ?? 0, scrolls: !keepsPlace)
        if keepsPlace { keptRevision = shownRevision }
        keepsPlace = false
    }

    /// The marks may have changed outside this window.
    func reloadMarks() {
        let keys = Set(marks.all.map(\.key))
        marked = Set(photos.indices.filter { keys.contains(photos[$0].mark.key) })
        paintRevision &+= 1
    }

    // MARK: - Filters

    private func passes(_ index: Int) -> Bool {
        let photo = photos[index]
        switch starFilter {
        case .all: break
        case .none: if photo.stars > 0 { return false }
        case .atLeast(let stars): if photo.stars < stars { return false }
        }
        switch editFilter {
        case .all: break
        case .edited: if !photo.edited { return false }
        case .notEdited: if photo.edited { return false }
        }
        return !markedOnly || marked.contains(index)
    }

    private func applyFilters(keeping wanted: Int? = nil, scrolls: Bool = true) {
        let keep = wanted ?? currentPhotoIndex ?? 0
        shown = photos.indices.filter(passes)
        sections = Self.sections(shown.map { photos[$0] }, byDay: shown.count == photos.count || shown.count > Self.flowLimit)
        // The same photo, or the next one that is still there.
        var low = 0, high = shown.count
        while low < high { let middle = (low + high) / 2; if shown[middle] < keep { low = middle + 1 } else { high = middle } }
        current = max(0, min(low, shown.count - 1))
        shownRevision &+= 1
        if shown.isEmpty { closeLarge() } else if scrolls { scroll(to: .centre(current)) }
        if isLarge { loadLarge() }
    }

    static func sections(_ photos: [YearPhoto], byDay: Bool) -> [YearSection] {
        var result: [YearSection] = []
        var start = 0
        while start < photos.count {
            let first = photos[start]
            var end = start + 1
            while end < photos.count, byDay ? photos[end].day == first.day : photos[end].month == first.month { end += 1 }
            let month = String(first.month)
            var folders: [String] = []
            if byDay {
                var folder = ""
                for photo in photos[start..<end] where photo.folder != folder {
                    folder = photo.folder
                    let name = shootName(folder)
                    if !folders.contains(name) { folders.append(name) }
                }
            }
            result.append(YearSection(monthTitle: result.last?.month == month ? nil : monthName(month, short: false),
                                      dayTitle: byDay ? dayName(String(first.day)) : nil,
                                      detail: (folders + ["\(end - start)"]).joined(separator: "  ·  "),
                                      month: month, range: start..<end))
            start = end
        }
        return result
    }

    static func shootName(_ folder: String) -> String { YearCatalog.shoot(folder).name }

    private static func date(_ text: String) -> Date? {
        LightroomMarks.timeFormatter.date(from: text + "T12:00:00")
    }

    private static func monthName(_ month: String, short: Bool) -> String {
        date(month + "-01").map { $0.formatted(.dateTime.month(short ? .abbreviated : .wide)) } ?? month
    }

    private static func dayName(_ day: String) -> String {
        date(day).map { $0.formatted(.dateTime.weekday(.wide).day().month(.wide)) } ?? day
    }

    // MARK: - Moving

    private var currentPhotoIndex: Int? { shown.indices.contains(current) ? shown[current] : nil }
    var currentPhoto: YearPhoto? { currentPhotoIndex.map { photos[$0] } }
    func photo(at position: Int) -> YearPhoto { photos[shown[position]] }
    func isMarked(at position: Int) -> Bool { marked.contains(shown[position]) }

    func select(_ position: Int, scrolls: Bool = true) {
        guard shown.indices.contains(position) else { return }
        current = position
        paintRevision &+= 1
        UserDefaults.standard.set(photos[shown[position]].id, forKey: positionKey)
        if scrolls { scroll(to: .item(position)) }
        if isLarge { loadLarge() }
    }

    func move(by step: Int) { select(current + step) }

    func moveRow(by step: Int) {
        guard geometry.frames.count == shown.count, !shown.isEmpty else { return }
        select(geometry.item(from: current, rows: step))
    }

    func jump(to month: String) {
        guard let section = sections.firstIndex(where: { $0.month == month }) else { return }
        select(sections[section].range.lowerBound, scrolls: false)
        scroll(to: .section(section))
    }

    private func scroll(to target: ScrollRequest.Target) {
        scrollRequest = ScrollRequest(target: target, token: (scrollRequest?.token ?? 0) &+ 1)
    }

    // MARK: - Mark and large view

    func toggleMark() {
        guard let index = currentPhotoIndex else { return }
        let mark = !marked.contains(index)
        let saved = marks.set([photos[index].mark], marked: mark)
        if saved {
            if mark { marked.insert(index) } else { marked.remove(index) }
            paintRevision &+= 1
        }
        onMarked(saved, mark)
    }

    func toggleLarge() { if isLarge { closeLarge() } else if !shown.isEmpty { isLarge = true; loadLarge() } }

    func closeLarge() {
        isLarge = false
        largeImage = nil
    }

    private func loadLarge() {
        guard let photo = currentPhoto else { return }
        largeToken &+= 1
        let token = largeToken, previews = previews
        largeImage = thumbs.image(photo.id) ?? largeImage
        Task {
            let image = await Task.detached(priority: .userInitiated) { previews.image(photo.id) }.value
            if token == largeToken, isLarge, let image { largeImage = image }
        }
    }

    /// Returns `true` when the key was used. Escape is `AppModel`'s.
    func handleKey(keyCode: UInt16, characters: String, bare: Bool) -> Bool {
        guard bare else { return false }
        switch keyCode {
        case AppModel.KeyCode.right: move(by: 1)
        case AppModel.KeyCode.left: move(by: -1)
        case AppModel.KeyCode.down: if isLarge { move(by: 1) } else { moveRow(by: 1) }
        case AppModel.KeyCode.up: if isLarge { move(by: -1) } else { moveRow(by: -1) }
        case AppModel.KeyCode.space, AppModel.KeyCode.ret, AppModel.KeyCode.enter: toggleLarge()
        default:
            guard characters == "p" else { return false }
            toggleMark()
        }
        return true
    }
}
