import Foundation

/// UserDefaults-backed preferences. Deliberate addition over the Python app, which persisted
/// neither of these (spec 07 §1).
public final class Preferences {
    public static let shared = Preferences(defaults: .standard)

    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        defaults.register(defaults: [
            Keys.showInfo: true,
            Keys.filmstripVisible: true,
            Keys.didImportLegacyCache: false,
            Keys.newestFirst: false,
            Keys.showFaces: true,
            Keys.faceDetection: false,
            Keys.groupScenes: false,
            Keys.remoteRating: false,
            Keys.gridCellSize: GridLayout.cell,
        ])
    }

    public enum Keys {
        public static let showInfo = "showInfo"
        public static let filmstripVisible = "filmstripVisible"
        public static let didImportLegacyCache = "didImportLegacyCache"
        public static let recentFolders = "recentFolders"
        /// Read only to migrate the old Newest First toggle into `sortOrder`.
        public static let newestFirst = "newestFirst"
        public static let sortOrder = "sortOrder"
        public static let showFaces = "showFaces"
        public static let faceDetection = "faceDetection"
        public static let groupScenes = "groupScenes"
        public static let remoteRating = "remoteRating"
        public static let gridCellSize = "gridCellSize"
    }

    /// Stored under the old info-overlay key, so the overlay's on/off carries over.
    public var showSidebar: Bool {
        get { defaults.bool(forKey: Keys.showInfo) }
        set { defaults.set(newValue, forKey: Keys.showInfo) }
    }

    public var filmstripVisible: Bool {
        get { defaults.bool(forKey: Keys.filmstripVisible) }
        set { defaults.set(newValue, forKey: Keys.filmstripVisible) }
    }

    public var didImportLegacyCache: Bool {
        get { defaults.bool(forKey: Keys.didImportLegacyCache) }
        set { defaults.set(newValue, forKey: Keys.didImportLegacyCache) }
    }

    public var sortOrder: SortOrder {
        get {
            if let raw = defaults.string(forKey: Keys.sortOrder), let order = SortOrder(rawValue: raw) {
                return order
            }
            return defaults.bool(forKey: Keys.newestFirst) ? .newestFirst : .oldestFirst
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.sortOrder) }
    }

    public var showFaces: Bool {
        get { defaults.bool(forKey: Keys.showFaces) }
        set { defaults.set(newValue, forKey: Keys.showFaces) }
    }

    public var faceDetection: Bool {
        get { defaults.bool(forKey: Keys.faceDetection) }
        set { defaults.set(newValue, forKey: Keys.faceDetection) }
    }

    public var groupScenes: Bool {
        get { defaults.bool(forKey: Keys.groupScenes) }
        set { defaults.set(newValue, forKey: Keys.groupScenes) }
    }

    /// Serve the phone page over Tailscale.
    public var remoteRating: Bool {
        get { defaults.bool(forKey: Keys.remoteRating) }
        set { defaults.set(newValue, forKey: Keys.remoteRating) }
    }

    /// Smallest edge of a grid cell in points, set with the sidebar's size slider.
    public var gridCellSize: Int {
        get { defaults.integer(forKey: Keys.gridCellSize) }
        set { defaults.set(newValue, forKey: Keys.gridCellSize) }
    }
}
