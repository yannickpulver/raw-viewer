import CoreGraphics
import Foundation

/// The wall's images in memory. Small cells get small images, so a screen of 1,500 tiny photos
/// needs no more memory than one of 100 larger ones.
@MainActor
final class YearThumbs {
    static let edges = [160, 256, 400]
    private static let memory = 500_000_000

    private let cache = NSCache<NSNumber, CGImage>()
    private let loader: Loader
    private(set) var edge = edges.last!
    private var space: CGColorSpace?
    /// The images that arrived since the last call, a few times per second at most.
    var onLoaded: ((Set<Int>) -> Void)?

    init(previews: YearPreviews) {
        cache.totalCostLimit = Self.memory
        loader = Loader(previews: previews)
        loader.deliver = { [weak self] images in
            MainActor.assumeIsolated {
                guard let self else { return }
                for image in images {
                    self.cache.setObject(image.image, forKey: Self.key(image.id, image.edge), cost: image.image.bytesPerRow * image.image.height)
                }
                self.onLoaded?(Set(images.map(\.id)))
            }
        }
    }

    /// The smallest size that covers a 3:2 cell, allowing a slight upscale.
    static func edge(rowHeight: Double, scale: Double) -> Int {
        edges.first { Double($0) >= rowHeight * 1.5 * scale * 0.8 } ?? edges.last!
    }

    /// Images that fit in memory with room to spare.
    static func capacity(edge: Int) -> Int { memory * 7 / 10 / (edge * edge * 4 * 2 / 3) }

    private static func key(_ id: Int, _ edge: Int) -> NSNumber { NSNumber(value: id * 1000 + edge) }

    /// In the wanted size, else in the one it was last shown in.
    func image(_ id: Int) -> CGImage? {
        if let image = cache.object(forKey: Self.key(id, edge)) { return image }
        for other in Self.edges where other != edge {
            if let image = cache.object(forKey: Self.key(id, other)) { return image }
        }
        return nil
    }

    /// Replaces everything asked for before. `near` is loaded after `visible`, as far as memory goes.
    /// - Parameter space: the screen's. Images in another one are converted by Core Animation on
    ///   the main thread, 0.3 ms each: a screen of tiny photos then takes 200 ms.
    func want(visible: [Int], near: [Int], edge: Int, space: CGColorSpace?) {
        self.edge = edge
        if space != self.space {
            self.space = space
            cache.removeAllObjects()
        }
        let room = max(0, Self.capacity(edge: edge) - visible.count)
        loader.replace((visible + near.prefix(room)).filter { cache.object(forKey: Self.key($0, edge)) == nil }, edge: edge, space: space)
    }

    /// After new previews were made.
    func forget() { cache.removeAllObjects() }
}

/// Decodes on 8 threads. What is wanted is one list that can be swapped at any time, so scrolling
/// and zooming never leave a queue of photos behind that nobody looks at anymore.
private final class Loader: @unchecked Sendable {
    struct Loaded { let id: Int; let edge: Int; let image: CGImage }

    private static let threads = 8
    private let previews: YearPreviews
    private let queue = DispatchQueue(label: "year-thumbs", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var wanted: ArraySlice<Int> = []
    private var edge = 0
    private var space: CGColorSpace?
    private var inFlight: Set<Int> = []
    private var running = 0
    private var finished: [Loaded] = []
    private var delivering = false
    /// Called on the main thread.
    var deliver: (([Loaded]) -> Void)?

    init(previews: YearPreviews) { self.previews = previews }

    func replace(_ ids: [Int], edge: Int, space: CGColorSpace?) {
        lock.lock()
        if edge != self.edge || space != self.space { inFlight = [] }
        self.space = space
        self.edge = edge
        wanted = ids[...]
        let start = min(Self.threads - running, ids.count)
        if start > 0 { running += start }
        lock.unlock()
        for _ in 0..<max(0, start) { queue.async { self.work() } }
    }

    private func next() -> (id: Int, edge: Int, space: CGColorSpace?)? {
        lock.lock()
        defer { lock.unlock() }
        while let id = wanted.popFirst() {
            if inFlight.insert(id).inserted { return (id, edge, space) }
        }
        running -= 1
        return nil
    }

    private func work() {
        while let (id, edge, space) = next() {
            let image = autoreleasepool { previews.thumbnail(id, edge: edge).map { Self.ready($0, space) } }
            lock.lock()
            if let image { finished.append(Loaded(id: id, edge: edge, image: image)) }
            let schedule = !delivering && !finished.isEmpty
            if schedule { delivering = true }
            lock.unlock()
            if schedule { DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { self.flush() } }
        }
    }

    /// The pixels as the screen wants them.
    private static func ready(_ image: CGImage, _ space: CGColorSpace?) -> CGImage {
        guard let space, space.model == .rgb,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return image }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage() ?? image
    }

    private func flush() {
        lock.lock()
        let images = finished
        finished = []
        delivering = false
        for image in images where image.edge == edge { inFlight.remove(image.id) }
        lock.unlock()
        deliver?(images)
    }
}
