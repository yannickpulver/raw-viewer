import AppKit
import SwiftUI

/// A whole year on one wall: months and filters on top, every photo below, the large view above it.
struct YearView: View {
    let model: AppModel
    @Bindable var year: YearModel

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                YearBar(model: model, year: year)
                Divider()
                wall
            }
            if year.isLarge { YearLargeView(year: year) }
            ZStack(alignment: .bottom) {
                Color.clear
                if let snackbar = model.library.snackbar { SnackbarView(text: snackbar.text) }
            }
            .allowsHitTesting(false)
        }
        .background(Theme.stripBackground)
        .focusEffectDisabled()
        .sheet(isPresented: $year.choosesPreviews) { YearPreviewsSheet(model: model, year: year) }
    }

    @ViewBuilder
    private var wall: some View {
        if let failure = year.failure {
            message(failure)
        } else if year.isLoading {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if year.shown.isEmpty {
            if !year.photos.isEmpty {
                message("No photos match these filters")
            } else if year.missing.isEmpty || model.yearBuilder?.year == year.year {
                message(year.missing.isEmpty ? "No photos of \(year.year)" : "The first photos appear in a moment")
            } else {
                VStack(spacing: 14) {
                    Text("\(year.missing.count.formatted()) photos of \(year.year) have no previews yet").foregroundStyle(Theme.dimText)
                    Button("Create Previews…") { year.choosesPreviews = true }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(model.yearBuilder != nil)
                }
                .font(.system(size: 13))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            YearWall(year: year, shownRevision: year.shownRevision, paintRevision: year.paintRevision,
                     rowHeight: year.rowHeight, scrollRequest: year.scrollRequest)
                .id(ObjectIdentifier(year))
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(Theme.dimText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct YearBar: View {
    let model: AppModel
    @Bindable var year: YearModel

    var body: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(year.months) { month in
                        Button { year.jump(to: month.id) } label: {
                            Text(month.title)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(year.visibleMonth == month.id ? .primary : .secondary)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(year.visibleMonth == month.id ? Color.white.opacity(0.14) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("\(month.count.formatted()) photos")
                    }
                }
            }
            if let builder = model.yearBuilder {
                HStack(spacing: 6) {
                    ProgressView(value: Double(builder.done), total: Double(max(1, builder.total))).frame(width: 70)
                    Text("\(builder.year == year.year ? "" : builder.year + ": ")\(builder.done.formatted()) of \(builder.total.formatted())\(builder.timeLeft.map { " · \($0) left" } ?? "")")
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                    Button("Stop") { builder.stop() }.help("What is done stays. Create the rest later")
                }
                .fixedSize()
            } else if !year.photos.isEmpty {
                Button("Update Previews…") { year.choosesPreviews = true }.help("Add missing photos and edits made since")
            }
            Text("\(year.shown.count.formatted()) shown · \(year.marked.count.formatted()) marked")
                .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            Picker("Stars", selection: $year.starFilter) {
                Text("All stars").tag(YearModel.StarFilter.all)
                Text("No stars").tag(YearModel.StarFilter.none)
                ForEach(1...4, id: \.self) { stars in
                    Text(String(repeating: "★", count: stars) + " or more").tag(YearModel.StarFilter.atLeast(stars))
                }
            }
            .labelsHidden().fixedSize()
            Picker("Edited", selection: $year.editFilter) {
                Text("Edited or not").tag(YearModel.EditFilter.all)
                Text("Edited").tag(YearModel.EditFilter.edited)
                Text("Not edited").tag(YearModel.EditFilter.notEdited)
            }
            .labelsHidden().fixedSize()
            Toggle("Marked only", isOn: $year.markedOnly).toggleStyle(.button)
            Slider(value: $year.rowHeight, in: YearModel.rowHeights).frame(width: 90).help("Photo size")
        }
        .controlSize(.small)
        .padding(.horizontal, 14).padding(.vertical, 7)
    }
}

/// `Space`: the current photo large, from the stored preview.
private struct YearLargeView: View {
    let year: YearModel

    var body: some View {
        ZStack {
            Color.black.opacity(0.92).contentShape(Rectangle()).onTapGesture { year.closeLarge() }
            VStack(spacing: 10) {
                if let image = year.largeImage {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                caption
            }
            .padding(16)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var caption: some View {
        let _ = year.paintRevision
        if let photo = year.currentPhoto {
            HStack(spacing: 8) {
                if year.isMarked(at: year.current) {
                    Text("Lr").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color(nsColor: LightroomBadge.blue), in: RoundedRectangle(cornerRadius: 3))
                }
                Text("\(photo.capture.replacingOccurrences(of: "T", with: " ").prefix(16))  ·  \(YearModel.shootName(photo.folder))  ·  \(photo.name)")
                    .foregroundStyle(Theme.panelText)
                if photo.stars > 0 { Text(String(repeating: "★", count: photo.stars)).foregroundStyle(Theme.ratingDot) }
                if photo.edited { Text("Edited").foregroundStyle(.secondary) }
            }
            .font(.system(size: 12, weight: .medium))
        }
    }
}

// MARK: - Wall

/// The plain values are there so SwiftUI notices a change; the canvas reads the model itself.
private struct YearWall: NSViewRepresentable {
    let year: YearModel
    let shownRevision: Int
    let paintRevision: Int
    let rowHeight: Double
    let scrollRequest: YearModel.ScrollRequest?

    func makeCoordinator() -> Coordinator { Coordinator(year: year) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(white: 20.0 / 255.0, alpha: 1)
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = context.coordinator.canvas
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        context.coordinator.attach(scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update() }

    @MainActor
    final class Coordinator: NSObject {
        let year: YearModel
        let canvas = YearCanvas()
        private weak var scroll: NSScrollView?
        private var laidOut: (shown: Int, width: CGFloat, rowHeight: Double)?
        private var painted = -1
        private var handledScroll = 0
        /// The photo in the middle of the window and where it is, for when the list changes.
        private var middle: (id: Int, offset: CGFloat)?
        private var loaded: (Range<Int>, Int)?

        init(year: YearModel) {
            self.year = year
            canvas.year = year
            super.init()
            year.thumbs.onLoaded = { [weak self] ids in self?.canvas.imagesLoaded(ids) }
        }

        func attach(_ scroll: NSScrollView) {
            self.scroll = scroll
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
            center.addObserver(self, selector: #selector(resized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        }

        @objc private func scrolled() { loadVisible() }
        @objc private func resized() { update() }

        func update() {
            guard let scroll, scroll.contentView.bounds.width > 50 else { return }
            let width = scroll.contentView.bounds.width
            let key = (shown: year.shownRevision, width: width, rowHeight: year.rowHeight)
            if laidOut == nil || laidOut! != key {
                // Zooming and resizing keep the photo in the middle of the window where it is.
                let old = year.geometry, clip = scroll.contentView.bounds
                let sameList = laidOut?.shown == key.shown
                let visible = old.items(from: clip.minY, to: clip.maxY)
                let anchor = !sameList || visible.isEmpty ? nil
                    : (visible.contains(year.current) ? year.current : visible.lowerBound + visible.count / 2)
                let offset = anchor.map { old.frames[$0].midY - clip.minY }
                let kept = year.keptRevision == year.shownRevision && !sameList ? middle : nil
                year.geometry = YearGeometry(aspects: year.shown.map { year.photos[$0].aspect }, sections: year.sections,
                                             width: width, rowHeight: year.rowHeight)
                laidOut = key
                canvas.frame = NSRect(x: 0, y: 0, width: width, height: max(year.geometry.height, clip.height))
                if let anchor, let offset { scrollTo(year.geometry.frames[anchor].midY - offset) }
                if let kept, let item = year.shown.firstIndex(where: { year.photos[$0].id == kept.id }) {
                    scrollTo(year.geometry.frames[item].midY - kept.offset)
                }
                loadVisible(fresh: true)
            }
            if painted != year.paintRevision {
                painted = year.paintRevision
                canvas.decorateAll()
            }
            if let request = year.scrollRequest, request.token != handledScroll {
                handledScroll = request.token
                perform(request.target)
            }
        }

        private func perform(_ target: YearModel.ScrollRequest.Target) {
            guard let clip = scroll?.contentView.bounds else { return }
            let geometry = year.geometry
            switch target {
            case .section(let section):
                guard geometry.sectionTops.indices.contains(section) else { return }
                scrollTo(geometry.sectionTops[section])
            case .centre(let item):
                guard geometry.frames.indices.contains(item) else { return }
                scrollTo(geometry.frames[item].midY - clip.height / 2)
            case .item(let item):
                guard geometry.frames.indices.contains(item) else { return }
                let frame = geometry.frames[item].insetBy(dx: 0, dy: -8)
                if frame.minY < clip.minY { scrollTo(frame.minY) } else if frame.maxY > clip.maxY { scrollTo(frame.maxY - clip.height) }
            }
        }

        private func scrollTo(_ y: CGFloat) {
            guard let scroll else { return }
            let limit = max(0, canvas.frame.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y), limit)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        /// Shows what is on screen and a bit more, and loads on screen first, then one screen
        /// further in both directions.
        private func loadVisible(fresh: Bool = false) {
            guard let clip = scroll?.contentView.bounds, !year.geometry.rows.isEmpty,
                  year.geometry.frames.count == year.shown.count else { return }
            let geometry = year.geometry
            let visible = geometry.items(from: clip.minY, to: clip.maxY)
            if !visible.isEmpty {
                let item = visible.lowerBound + visible.count / 2
                middle = (year.photo(at: item).id, geometry.frames[item].midY - clip.minY)
            }
            let edge = YearThumbs.edge(rowHeight: year.rowHeight, scale: Double(canvas.window?.backingScaleFactor ?? 2))
            guard fresh || loaded == nil || loaded! != (visible, edge) else { return }
            loaded = (visible, edge)
            let near = geometry.items(from: clip.minY - clip.height, to: clip.maxY + clip.height)
            year.thumbs.want(visible: visible.map { year.photo(at: $0).id },
                             near: near.filter { !visible.contains($0) }.map { year.photo(at: $0).id }, edge: edge,
                             space: canvas.window?.colorSpace?.cgColorSpace)
            let top = clip.minY - clip.height / 3, bottom = clip.maxY + clip.height / 3
            canvas.show(geometry.items(from: top, to: bottom), sections: geometry.sections(from: top, to: bottom), fresh: fresh)
            if let first = visible.first(where: { geometry.frames[$0].minY >= clip.minY }) ?? visible.first {
                let month = String(year.photo(at: first).month)
                if year.visibleMonth != month {
                    DispatchQueue.main.async { [year] in year.visibleMonth = month }
                }
            }
        }
    }
}

/// One layer per photo on screen, so scrolling only moves them: nothing is painted again. Painting
/// into one large view took 150 ms and more per step with 700 photos on screen.
final class YearCanvas: NSView {
    weak var year: YearModel?

    private final class Cell {
        let layer = CALayer()
        var label: CALayer?
        var badge: CALayer?
        var photo = -1
        var image: CGImage?
        var labelKey = -1
        var badgeKey = -1
    }

    /// By position in `shown`.
    private var cells: [Int: Cell] = [:]
    private var spare: [Cell] = []
    private var headings: [Int: CALayer] = [:]
    private var headingsRevision = -1
    private var onScreen: (items: Range<Int>, sections: Range<Int>) = (0..<0, 0..<0)
    /// The pictures of labels and badges, each made once.
    private var pictures: [Int: CGImage] = [:]
    private var scale: CGFloat { window?.backingScaleFactor ?? 2 }

    private static let star = NSColor(red: 1, green: 200.0 / 255.0, blue: 50.0 / 255.0, alpha: 1)
    private static let empty = CGColor(gray: 34.0 / 255.0, alpha: 1)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        pictures = [:]
        headingsRevision = -1
        for cell in cells.values { cell.labelKey = -1; cell.badgeKey = -1 }
        show(onScreen.items, sections: onScreen.sections, fresh: true)
    }

    private func quietly(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    // MARK: - Cells

    /// - Parameter fresh: the layout or the list changed, so nothing on screen can stay as it is.
    func show(_ items: Range<Int>, sections: Range<Int>, fresh: Bool) {
        guard let year, let layer, year.geometry.frames.count == year.shown.count, items.upperBound <= year.shown.count else { return }
        onScreen = (items, sections)
        quietly {
            for (item, cell) in cells where !items.contains(item) {
                cell.layer.isHidden = true
                cells[item] = nil
                spare.append(cell)
            }
            for item in items where fresh || cells[item] == nil {
                let cell = cells[item] ?? spare.popLast() ?? {
                    let cell = Cell()
                    cell.layer.backgroundColor = Self.empty
                    cell.layer.isOpaque = true
                    layer.addSublayer(cell.layer)
                    return cell
                }()
                cells[item] = cell
                cell.layer.isHidden = false
                cell.layer.frame = year.geometry.frames[item]
                cell.photo = year.photo(at: item).id
                setImage(cell)
                decorate(cell, item)
            }
            let sameList = headingsRevision == year.shownRevision
            headingsRevision = year.shownRevision
            for (section, heading) in headings where !sameList || !sections.contains(section) {
                heading.removeFromSuperlayer()
                headings[section] = nil
            }
            if fresh { for (section, heading) in headings { heading.frame.origin.y = year.geometry.sectionTops[section] } }
            for section in sections where headings[section] == nil {
                let heading = makeHeading(section, year)
                layer.addSublayer(heading)
                headings[section] = heading
            }
        }
    }

    var photosOnScreen: Int { layer?.sublayers?.filter { layer in !layer.isHidden && cells.values.contains { $0.layer === layer } }.count ?? 0 }

    private func setImage(_ cell: Cell) {
        let image = year?.thumbs.image(cell.photo)
        guard image !== cell.image else { return }
        cell.image = image
        cell.layer.contents = image
    }

    func imagesLoaded(_ ids: Set<Int>) {
        quietly { for cell in cells.values where ids.contains(cell.photo) { setImage(cell) } }
    }

    /// Marks and the current photo.
    func decorateAll() {
        quietly { for (item, cell) in cells { decorate(cell, item) } }
    }

    private func decorate(_ cell: Cell, _ item: Int) {
        guard let year, year.shown.indices.contains(item) else { return }
        let photo = year.photo(at: item), size = cell.layer.bounds.size, small = size.height < 90
        cell.layer.borderWidth = item == year.current ? 2 : 0
        cell.layer.borderColor = .white

        var key = photo.stars == 0 && !photo.edited ? 0 : photo.stars * 8 + (photo.edited ? 4 : 0) + (small ? 2 : 0) + 1
        if key != 0, (labelPicture(key, photo, small)?.width).map({ CGFloat($0) / scale >= size.width }) ?? true { key = 0 }
        if key != cell.labelKey || key != 0 {
            let inset: CGFloat = small ? 2 : 5
            cell.label = place(cell.label, in: cell, picture: key == 0 ? nil : labelPicture(key, photo, small)) {
                CGPoint(x: inset, y: size.height - inset - $0.height)
            }
            cell.labelKey = key
        }
        let badge = year.isMarked(at: item) ? (small ? 2 : 1) : 0
        if badge != cell.badgeKey {
            cell.badge = place(cell.badge, in: cell, picture: badge == 0 ? nil : badgePicture(small)) { _ in .zero }
            cell.badgeKey = badge
        }
    }

    private func place(_ existing: CALayer?, in cell: Cell, picture: CGImage?, at origin: (CGSize) -> CGPoint) -> CALayer? {
        guard let picture else {
            existing?.removeFromSuperlayer()
            return nil
        }
        let layer = existing ?? CALayer()
        if existing == nil { cell.layer.addSublayer(layer) }
        let size = CGSize(width: CGFloat(picture.width) / scale, height: CGFloat(picture.height) / scale)
        layer.contents = picture
        layer.frame = CGRect(origin: origin(size), size: size)
        return layer
    }

    // MARK: - Pictures

    private func picture(_ size: CGSize, _ draw: () -> Void) -> CGImage? {
        let width = Int((size.width * scale).rounded(.up)), height = Int((size.height * scale).rounded(.up))
        guard let context = CGContext(data: nil, width: max(1, width), height: max(1, height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    private func labelPicture(_ key: Int, _ photo: YearPhoto, _ small: Bool) -> CGImage? {
        if let known = pictures[key] { return known }
        let font: CGFloat = small ? 8 : 10
        let text = NSMutableAttributedString()
        if photo.stars > 0 {
            text.append(NSAttributedString(string: String(repeating: "★", count: photo.stars),
                                           attributes: [.font: NSFont.systemFont(ofSize: font), .foregroundColor: Self.star]))
        }
        if photo.edited {
            text.append(NSAttributedString(string: (photo.stars > 0 ? " " : "") + "Edited",
                                           attributes: [.font: NSFont.systemFont(ofSize: font, weight: .medium), .foregroundColor: NSColor.white]))
        }
        let size = CGSize(width: text.size().width + 8, height: text.size().height + 2)
        pictures[key] = picture(size) {
            NSColor(white: 0, alpha: 0.65).setFill()
            NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 3, yRadius: 3).fill()
            text.draw(at: NSPoint(x: 4, y: 1))
        }
        return pictures[key]
    }

    private func badgePicture(_ small: Bool) -> CGImage? {
        let key = small ? -2 : -1
        if pictures[key] == nil {
            pictures[key] = picture(CGSize(width: 36, height: 30)) { LightroomBadge.draw(cellX: 0, cellY: 0, compact: small) }
        }
        return pictures[key]
    }

    private func makeHeading(_ index: Int, _ year: YearModel) -> CALayer {
        let section = year.sections[index], width = 1400.0
        let month = section.monthTitle == nil ? 0 : YearGeometry.monthHeader, day = section.dayTitle == nil ? 0 : YearGeometry.dayHeader
        let layer = CALayer()
        layer.frame = CGRect(x: YearGeometry.margin, y: year.geometry.sectionTops[index], width: width, height: month + day)
        layer.contents = picture(layer.bounds.size) {
            if let title = section.monthTitle {
                draw(title, detail: section.dayTitle == nil ? section.detail : "", size: 22, y: 0, height: month)
            }
            if let title = section.dayTitle { draw(title, detail: section.detail, size: 13, y: month, height: day) }
        }
        return layer
    }

    private func draw(_ title: String, detail: String, size: CGFloat, y: Double, height: Double) {
        let text = NSMutableAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold),
                                                                         .foregroundColor: NSColor.white])
        if !detail.isEmpty {
            text.append(NSAttributedString(string: "  ·  " + detail, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium),
                                                                                 .foregroundColor: NSColor(white: 0.55, alpha: 1)]))
        }
        text.draw(at: NSPoint(x: 0, y: y + (height - text.size().height) / 2 + 2))
    }

    // MARK: - Mouse

    private func item(_ event: NSEvent) -> Int? { year?.geometry.item(at: convert(event.locationInWindow, from: nil)) }

    override func mouseDown(with event: NSEvent) {
        guard let year, let item = item(event) else { return }
        year.select(item, scrolls: false)
        if event.clickCount == 2 { year.toggleLarge() }
    }
}
