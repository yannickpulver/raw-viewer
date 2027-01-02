import AppKit
import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    let model: AppModel
    var library: Library { model.library }

    var body: some View {
        let files = library.files
        let index = library.index
        let ratings = library.ratings
        let scheduler = library.scheduler
        let thumbRevision = scheduler.thumbs80.count &+ scheduler.gridThumbRevision &+ scheduler.previewRevision
        let showFilmstrip = !files.isEmpty && library.filmstripVisible && library.displayMode != .grid

        Group {
            if let year = model.year {
                YearView(model: model, year: year)
            } else {
                VStack(spacing: 0) {
                    // The sidebar sits beside the image area only; the filmstrip below keeps the full width.
                    HStack(spacing: 0) {
                        ZStack {
                            // Only the image area runs under the transparent toolbar; the overlays stay
                            // inside the safe area so nothing of theirs can hide behind a toolbar item.
                            contentArea
                                .ignoresSafeArea(edges: .top)
                            overlays
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if library.folder != nil && library.showSidebar {
                            Sidebar(model: model)
                        } else if showsLaunchScreen {
                            SessionPanel(model: model)
                        }
                    }

                    if showFilmstrip {
                        FilmstripView(
                            model: FilmstripModel(files: files, index: index, ratings: ratings,
                                                  scenes: library.scenes,
                                                  thumbRevision: thumbRevision,
                                                  ratingsRevision: library.ratingsRevision,
                                                  isSelected: { library.isSelected(index: $0) },
                                                  selectionRevision: library.selectionRevision,
                                                  selectedURLs: { library.selectedFiles.map(\.url) },
                                                  thumb: { scheduler.thumb80(for: $0) },
                                                  stackSize: { library.collapsedStackSize($0) },
                                                  isMarkedForLightroom: { library.isMarkedForLightroom($0) }),
                            onClick: { index, modifiers in library.click(index: index, modifiers: modifiers) },
                            onVisibleRange: { library.filmstripVisibleRange($0) })
                        .frame(height: Theme.filmstripHeight)
                        .background(Theme.stripArea)
                    }
                }
            }
        }
        .background(Theme.windowBackground.ignoresSafeArea())
        .overlay { centredOverlays }
        .toolbar { MainToolbar(model: model) }
        // Spec 01 §1: the toolbar floats over the photo, so it gets no background of its own.
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        // The title stays hidden in the window, but Mission Control and the Window menu use it.
        .navigationTitle(model.year?.year ?? library.windowTitle)
        // The window is always black, so the chrome's system materials and controls are
        // pinned to the dark appearance regardless of the system setting.
        .colorScheme(.dark)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleDrop(providers)
        }
        .onChange(of: library.currentFile?.url) { _, _ in syncVideo() }
        .onChange(of: library.viewMode) { _, _ in syncVideo() }
        .onChange(of: library.isCompareActive) { _, _ in syncVideo() }
        .onChange(of: library.displayMode) { _, new in
            if new == .grid { model.video.pause() }
        }
        .onChange(of: library.folder) { _, new in
            if new == nil { model.video.stop() } else { model.closeYear() }
        }
        .task(id: library.snackbar?.id) {
            guard let event = library.snackbar else { return }
            try? await Task.sleep(nanoseconds: UInt64(event.durationMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            library.clearSnackbar()
        }
        .task(id: model.showStats) {
            // Spec 01 §6: refresh every second while the overlay is visible.
            while model.showStats && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                model.statsTick &+= 1
            }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var contentArea: some View {
        let files = library.files
        if library.displayMode == .grid, !files.isEmpty {
            gridPane
        } else if files.isEmpty {
            if library.isScanning {
                Color.black
            } else if library.hasLoadedFolder {
                Color.black
                Text("No images match this filter")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.dimText)
            } else {
                Color.black
            }
        } else if library.displayMode == .duel {
            DuelPane(model: model)
        } else if library.isCompareActive {
            comparePanes
        } else if model.showsVideo {
            VideoPane(controller: model.video)
        } else {
            singleCanvas
        }
    }

    private func image(for file: MediaFile?) -> CGImage? {
        guard let file else { return nil }
        // Spec 04 §7: the 80 px thumbnail is the placeholder until the preview lands.
        return library.scheduler.preview(for: file.url) ?? library.scheduler.thumb80(for: file.url)
    }

    private var singleCanvas: some View {
        SingleCanvasPane(model: model, image: image(for: library.currentFile))
    }

    /// Spec 01 §9: 50/50, left pinned, focused pane gets a 2 px amber border.
    private var comparePanes: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                CanvasView(image: image(for: library.pinnedFile),
                           url: library.pinnedFile?.url,
                           rotationToken: model.compareRotationToken,
                           zoomToken: 0,
                           onNavigate: { _ in },
                           onFocus: { library.focusPane(.left) })
                    .frame(width: geometry.size.width / 2)
                    .border(library.focusedPane == .left ? Theme.amberBorder : Color.clear, width: 2)
                CanvasView(image: image(for: library.currentFile),
                           url: library.currentFile?.url,
                           rotationToken: model.rotationToken,
                           zoomToken: model.zoomToken,
                           onNavigate: { library.navigate(by: $0) },
                           onFocus: { library.focusPane(.right) })
                    .frame(width: geometry.size.width / 2)
                    .border(library.focusedPane == .right ? Theme.amberBorder : Color.clear, width: 2)
            }
        }
    }

    private var gridPane: some View {
        let scheduler = library.scheduler
        return GridView(
            model: GridModel(files: library.files, index: library.index, ratings: library.ratings,
                             days: library.days,
                             groups: library.state.gridGroups,
                             dayJumpRevision: library.dayJumpRevision,
                             thumbRevision: scheduler.thumbs80.count &+ scheduler.gridThumbRevision,
                             ratingsRevision: library.ratingsRevision,
                             isSelected: { library.isSelected(index: $0) },
                             selectionRevision: library.selectionRevision,
                             selectedURLs: { library.selectedFiles.map(\.url) },
                             gridThumb: { scheduler.gridThumb(for: $0) },
                             thumb80: { scheduler.thumb80(for: $0) },
                             stackSize: { library.collapsedStackSize($0) },
                             isMarkedForLightroom: { library.isMarkedForLightroom($0) },
                             cellSize: library.gridCellSize),
            onClick: { index, modifiers in library.click(index: index, modifiers: modifiers) },
            onActivate: { library.select(index: $0); library.toggleGrid() },
            onLayout: { columns, cellPixels in
                if library.gridColumns != columns { library.gridColumns = columns }
                if library.gridCellPixels != cellPixels { library.gridCellPixels = cellPixels }
            },
            onVisibleRange: { library.gridVisibleRange($0) })
        .background(Theme.stripBackground)
        .overlay {
            if library.quickPreview, let file = library.currentFile {
                QuickPreview(library: library, file: file)
            }
        }
    }

    // MARK: - Chrome

    /// Nothing open and nothing loading: recent folders left, session panel right.
    private var showsLaunchScreen: Bool {
        library.files.isEmpty && !library.isScanning && !library.hasLoadedFolder
    }

    @ViewBuilder
    private var overlays: some View {
        // The reader stays inside the safe area, because only there does it report the toolbar
        // height; the badge then ignores that area and pads itself down below the toolbar.
        GeometryReader { geometry in
            LoadingBadge(library: library, toolbarHeight: geometry.safeAreaInsets.top)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .ignoresSafeArea(edges: .top)
        }
        if showsLaunchScreen {
            LaunchRecents(model: model)
        }
        ZStack(alignment: .bottomLeading) {
            Color.clear
            CornerButtons(model: model)
        }
        ZStack(alignment: .bottom) {
            Color.clear
            if let snackbar = library.snackbar { SnackbarView(text: snackbar.text) }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var centredOverlays: some View {
        ZStack {
            if let text = library.scanProgressText, library.isScanning, !library.isReadingDates {
                ScanningLabel(text: text)
            }
            if let status = library.resolveStatus, !status.isEmpty {
                ResolveStatusView(text: status)
            }
            if model.showStats {
                let _ = model.statsTick
                StatsOverlay(lines: library.statsLines()) { model.showStats = false }
            }
            if model.showHelp {
                HelpOverlay { model.showHelp = false }
            }
        }
    }

    // MARK: - Helpers

    /// Compare shows a video's poster frame only, so it never plays one.
    private func syncVideo() {
        if model.showsVideo, !library.isCompareActive, let file = library.currentFile {
            model.video.open(file.url)
        } else {
            model.video.stop()
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        // The completion handlers fire on arbitrary queues, concurrently, so the results are
        // collected under a lock and slotted by index to keep the drop order stable.
        let lock = NSLock()
        var collected = [URL?](repeating: nil, count: providers.count)
        let group = DispatchGroup()
        for (offset, provider) in providers.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    lock.lock()
                    collected[offset] = url
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            model.openFirstDirectory(in: collected.compactMap { $0 })
        }
        return true
    }
}

/// The single-image canvas. Its own view so the face results, which land several times a
/// second during a sweep, re-render only the canvas and `FacePanel`, not the whole window.
/// `Space` in the grid: the current file large above the dimmed grid, like Finder's Quick
/// Look. Arrows keep moving through the grid underneath; a click on the backdrop closes it.
private struct QuickPreview: View {
    let library: Library
    let file: MediaFile

    var body: some View {
        let scheduler = library.scheduler
        let image = scheduler.preview(for: file.url) ?? scheduler.gridThumb(for: file.url)
            ?? scheduler.thumb80(for: file.url)
        ZStack {
            Color.black.opacity(0.8)
                .contentShape(Rectangle())
                .onTapGesture { library.closeQuickPreview() }
            VStack(spacing: 10) {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: .black.opacity(0.6), radius: 20, y: 6)
                        // A click on the photo opens it in the single view.
                        .onTapGesture { library.toggleGrid() }
                } else {
                    ProgressView().controlSize(.small)
                }
                caption
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Below the toolbar, which floats over the grid.
            .padding(.top, 64).padding([.horizontal, .bottom], 32)
            .allowsHitTesting(image != nil)
        }
    }

    private var caption: some View {
        let rating = library.ratings[file.url] ?? 0
        return HStack(spacing: 8) {
            Text(file.url.lastPathComponent)
                .foregroundStyle(Theme.panelText)
            if rating > 0 {
                Text(String(repeating: "★", count: rating))
                    .foregroundStyle(Theme.ratingDot)
            } else if rating == -1 {
                Text("✕").foregroundStyle(Theme.rejectRed)
            }
        }
        .font(.system(size: 12, weight: .medium))
    }
}

private struct SingleCanvasPane: View {
    let model: AppModel
    let image: CGImage?
    var library: Library { model.library }

    var body: some View {
        let file = library.currentFile
        CanvasView(image: image,
                   url: file?.url,
                   rotationToken: model.rotationToken,
                   zoomToken: model.zoomToken,
                   faces: library.showsFaces ? file.flatMap { library.faceIndex.faces(for: $0.url) } ?? [] : [],
                   faceFocusToken: model.faceFocusToken,
                   faceFocus: model.faceFocus,
                   onNavigate: { library.navigate(by: $0) },
                   onFocus: {})
    }
}
