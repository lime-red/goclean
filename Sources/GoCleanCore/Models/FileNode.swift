import Foundation

/// Semantic file category used for visual coloring in the Luminous Orbital Map and analytics.
public enum FileCategory: String, CaseIterable, Codable, Sendable, Hashable {
    case applications = "Applications"
    case media = "Media"
    case developer = "Developer"
    case caches = "Caches"
    case documents = "Documents"
    case archives = "Archives"
    case system = "System"
    case other = "Other"

    public static func classify(name: String, isDirectory: Bool, parentName: String? = nil) -> FileCategory {
        let lower = name.lowercased()

        if isDirectory {
            if lower.hasSuffix(".app") || lower == "applications" {
                return .applications
            }
            if lower == "node_modules" || lower == "deriveddata" || lower == "target" ||
                lower == ".build" || lower == "pods" || lower == ".gradle" ||
                lower == ".next" || lower == ".nuxt" || lower == ".venv" || lower == "venv" ||
                lower == "__pycache__" || lower == ".git" || lower == "developer" {
                return .developer
            }
            if lower == "caches" || lower.contains("cache") || lower == "logs" || lower == "tmp" {
                return .caches
            }
            if lower == "movies" || lower == "music" || lower == "pictures" || lower == "photos" {
                return .media
            }
            if lower == "documents" || lower == "desktop" {
                return .documents
            }
            if lower == "system" || lower == "library" || lower == "private" {
                return .system
            }
            return .other
        }

        let ext = (lower as NSString).pathExtension
        switch ext {
        case "app", "pkg", "mpkg", "prefpane", "plugin", "kext", "framework", "dylib":
            return .applications
        case "mov", "mp4", "mkv", "avi", "m4v", "webm", "flv", "wmv", "mts", "m2ts",
             "mp3", "wav", "flac", "aac", "m4a", "ogg", "aiff",
             "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "raw", "cr2", "nef", "arw", "dng", "tiff", "psd", "svg":
            return .media
        case "swift", "rs", "ts", "tsx", "js", "jsx", "py", "go", "c", "cpp", "h", "hpp", "m", "mm",
             "java", "kt", "rb", "php", "cs", "sh", "zsh", "bash", "json", "yaml", "yml", "toml",
             "xml", "html", "css", "scss", "sql", "o", "a", "pyc", "class", "jar", "wasm", "dSYM", "map":
            return .developer
        case "cache", "log", "ips", "crash", "diag", "dmp", "core", "tmp", "temp", "swp", "ds_store":
            return .caches
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key",
             "txt", "md", "rtf", "csv", "epub", "sketch", "fig":
            return .documents
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "iso", "img", "sparseimage", "sparsebundle":
            return .archives
        default:
            if let parent = parentName?.lowercased(), parent.contains("cache") {
                return .caches
            }
            return .other
        }
    }
}

/// How much of a folder's whole subtree is downloaded, for cloud storage folders.
public struct CloudTally: Equatable, Sendable {
    /// Files whose contents are only in the cloud (`SF_DATALESS` placeholders).
    public var cloudOnlyFiles: Int = 0
    /// Files stored on this Mac, not counting Finder's own files such as `.DS_Store`.
    public var downloadedFiles: Int = 0
    /// The full size of the cloud-only files, as stored online.
    public var cloudOnlyBytes: UInt64 = 0
    /// Folders inside that the scan didn't walk into or couldn't read, whose contents are unknown.
    public var unscannedFolders: Int = 0

    public init(cloudOnlyFiles: Int = 0, downloadedFiles: Int = 0, cloudOnlyBytes: UInt64 = 0, unscannedFolders: Int = 0) {
        self.cloudOnlyFiles = cloudOnlyFiles
        self.downloadedFiles = downloadedFiles
        self.cloudOnlyBytes = cloudOnlyBytes
        self.unscannedFolders = unscannedFolders
    }

    mutating func add(_ other: CloudTally) {
        cloudOnlyFiles += other.cloudOnlyFiles
        downloadedFiles += other.downloadedFiles
        cloudOnlyBytes &+= other.cloudOnlyBytes
        unscannedFolders += other.unscannedFolders
    }

    mutating func subtract(_ other: CloudTally) {
        cloudOnlyFiles = max(0, cloudOnlyFiles - other.cloudOnlyFiles)
        downloadedFiles = max(0, downloadedFiles - other.downloadedFiles)
        cloudOnlyBytes = cloudOnlyBytes > other.cloudOnlyBytes ? cloudOnlyBytes - other.cloudOnlyBytes : 0
        unscannedFolders = max(0, unscannedFolders - other.unscannedFolders)
    }
}

/// Memory-compact tree node representing a scanned file or directory.
/// Stores only the single path component `name` and reconstructs the full URL via parent links.
public final class FileNode: Identifiable, @unchecked Sendable {
    public let id: UUID
    public let name: String
    public let isDirectory: Bool
    public var physicalSize: UInt64
    public var logicalSize: UInt64
    public var fileCount: Int
    public let modificationDate: Date?
    public let category: FileCategory
    public let isCloudPlaceholder: Bool
    /// Set when this directory is a mount point the scan did not descend into.
    public let unscannedMount: MountKind?
    /// True when the scan wasn't allowed to read this folder, so its contents and size are unknown.
    public internal(set) var isUnreadable: Bool
    /// Folders anywhere inside this one that the scan wasn't allowed to read, not counting itself.
    /// Kept by `finalizeTree()` and the edits below.
    public private(set) var unreadableFolderCount: Int
    /// True in a running scan's live tree for a folder the scan hasn't opened yet, so it isn't known
    /// whether it can be read. Stays true in the tree a stopped scan leaves behind.
    public let isAwaitingScan: Bool
    public weak var parent: FileNode?
    public var children: [FileNode]
    /// Totals for the whole subtree of a directory, kept by `finalizeTree()` and the edits below.
    private var subtreeCloudTally = CloudTally()

    /// Set only on the root node of a scan tree.
    private let rootBaseURL: URL?

    public init(
        id: UUID = UUID(),
        name: String,
        isDirectory: Bool,
        physicalSize: UInt64 = 0,
        logicalSize: UInt64 = 0,
        fileCount: Int = 0,
        modificationDate: Date? = nil,
        category: FileCategory? = nil,
        isCloudPlaceholder: Bool = false,
        unscannedMount: MountKind? = nil,
        isUnreadable: Bool = false,
        unreadableFolderCount: Int = 0,
        isAwaitingScan: Bool = false,
        parent: FileNode? = nil,
        children: [FileNode] = [],
        rootBaseURL: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.isDirectory = isDirectory
        self.physicalSize = physicalSize
        self.logicalSize = logicalSize
        self.fileCount = fileCount
        self.modificationDate = modificationDate
        self.category = category ?? FileCategory.classify(name: name, isDirectory: isDirectory, parentName: parent?.name)
        self.isCloudPlaceholder = isCloudPlaceholder
        self.unscannedMount = unscannedMount
        self.isUnreadable = isUnreadable
        self.unreadableFolderCount = unreadableFolderCount
        self.isAwaitingScan = isAwaitingScan
        self.parent = parent
        self.children = children
        self.rootBaseURL = rootBaseURL
    }

    /// Reconstructs the full file URL by walking up the parent chain.
    public var url: URL {
        if let rootBaseURL {
            return rootBaseURL
        }
        var components: [String] = []
        var cursor: FileNode? = self
        var base: URL?
        while let node = cursor {
            if let r = node.rootBaseURL {
                base = r
                break
            }
            components.append(node.name)
            cursor = node.parent
        }
        var built = base ?? URL(fileURLWithPath: "/")
        for component in components.reversed() {
            built.appendPathComponent(component, isDirectory: false)
        }
        return built
    }

    /// Finder's own bookkeeping files, which it leaves in folders it has shown. They don't make a
    /// folder "downloaded".
    public static func isFinderMetadata(name: String) -> Bool {
        name == ".DS_Store" || name == ".localized" || name == "Icon\r" || name.hasPrefix("._")
    }

    /// Cloud-only and downloaded file counts for this node's whole subtree (or for this file).
    public var cloudTally: CloudTally {
        if isDirectory {
            return hasKnownSize ? subtreeCloudTally : CloudTally(unscannedFolders: 1)
        }
        if isCloudPlaceholder {
            return CloudTally(cloudOnlyFiles: 1, cloudOnlyBytes: logicalSize)
        }
        return Self.isFinderMetadata(name: name) ? CloudTally() : CloudTally(downloadedFiles: 1)
    }

    /// A folder with cloud-only files in it and nothing downloaded anywhere inside (Finder's own files
    /// aside). Worked out from the scan; the folder itself has no such status.
    public var isEntirelyCloudOnly: Bool {
        guard isDirectory else { return false }
        let tally = cloudTally
        return tally.cloudOnlyFiles > 0 && tally.downloadedFiles == 0 && tally.unscannedFolders == 0
    }

    /// False for a folder whose contents weren't scanned: a skipped mount point, or one the scan
    /// wasn't allowed to read. Its `physicalSize` of 0 means "unknown", not "empty".
    public var hasKnownSize: Bool {
        unscannedMount == nil && !isUnreadable
    }

    /// Whether this item may be staged for deletion. Never when its contents are unknown.
    public var canBeStaged: Bool { hasKnownSize && !isAwaitingScan }

    /// The ones of `paths` that this tree shows as folders the scan couldn't read.
    public func unreadablePaths(among paths: [String]) -> [String] {
        paths.filter { descendant(atPath: $0)?.isUnreadable == true }
    }

    /// How many unreadable folders this node adds to its parent's `unreadableFolderCount`.
    private var unreadableContribution: Int {
        isUnreadable ? 1 : unreadableFolderCount
    }

    /// The order of a folder's children: largest first, then by name, with folders the scan
    /// couldn't read after everything else, because their size is unknown rather than 0.
    static func listOrder(_ lhs: FileNode, _ rhs: FileNode) -> Bool {
        if lhs.isUnreadable != rhs.isUnreadable { return rhs.isUnreadable }
        if lhs.physicalSize != rhs.physicalSize { return lhs.physicalSize > rhs.physicalSize }
        return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
    }

    /// Ancestor chain from root down to `self` (inclusive) for breadcrumb navigation.
    public var breadcrumbChain: [FileNode] {
        var chain: [FileNode] = []
        var cursor: FileNode? = self
        while let node = cursor {
            chain.append(node)
            cursor = node.parent
        }
        return chain.reversed()
    }

    /// Dominant category for directories based on the largest children, or own category for files.
    public var dominantCategory: FileCategory {
        guard isDirectory, !children.isEmpty else { return category }
        if category != .other { return category }
        var totals: [FileCategory: UInt64] = [:]
        for child in children.prefix(24) {
            totals[child.category, default: 0] += child.physicalSize
        }
        return totals.max(by: { $0.value < $1.value })?.key ?? .other
    }

    /// Recomputes sizes recursively and sorts children descending by physical size.
    public func finalizeTree() {
        guard isDirectory else { return }
        var totalPhys: UInt64 = 0
        var totalLog: UInt64 = 0
        var totalFiles = 0
        var tally = CloudTally()
        var unreadable = 0
        for child in children {
            if child.isDirectory {
                child.finalizeTree()
            }
            totalPhys &+= child.physicalSize
            totalLog &+= child.logicalSize
            totalFiles += child.isDirectory ? child.fileCount : 1
            tally.add(child.cloudTally)
            unreadable += child.unreadableContribution
        }
        self.subtreeCloudTally = tally
        self.unreadableFolderCount = unreadable
        children.sort(by: Self.listOrder)
        self.physicalSize = totalPhys
        self.logicalSize = totalLog
        self.fileCount = totalFiles
    }

    /// Removes a deleted child node by URL and propagates the byte delta up to the root.
    @discardableResult
    public func removeNode(at targetURL: URL) -> Bool {
        let standardized = targetURL.standardizedFileURL.path
        return removeNode(standardizedPath: standardized)
    }

    private func removeNode(standardizedPath: String) -> Bool {
        if let idx = children.firstIndex(where: { $0.url.standardizedFileURL.path == standardizedPath }) {
            let removed = children.remove(at: idx)
            let deltaPhys = removed.physicalSize
            let deltaLog = removed.logicalSize
            let deltaFiles = removed.isDirectory ? removed.fileCount : 1
            propagateSubtraction(physical: deltaPhys, logical: deltaLog, files: deltaFiles, tally: removed.cloudTally, unreadable: removed.unreadableContribution)
            return true
        }
        for child in children where child.isDirectory {
            let childPath = child.url.standardizedFileURL.path
            if standardizedPath.hasPrefix(childPath + "/") {
                if child.removeNode(standardizedPath: standardizedPath) {
                    return true
                }
            }
        }
        return false
    }

    private func propagateSubtraction(physical: UInt64, logical: UInt64, files: Int, tally: CloudTally, unreadable: Int) {
        var cursor: FileNode? = self
        while let node = cursor {
            node.subtreeCloudTally.subtract(tally)
            node.unreadableFolderCount = max(0, node.unreadableFolderCount - unreadable)
            node.physicalSize = node.physicalSize > physical ? node.physicalSize - physical : 0
            node.logicalSize = node.logicalSize > logical ? node.logicalSize - logical : 0
            node.fileCount = max(0, node.fileCount - files)
            node.children.sort(by: Self.listOrder)
            cursor = node.parent
        }
    }

    /// Swaps `old` (a direct child) for `new`, typically a placeholder for the scan of that folder,
    /// and carries the size difference up to the root. Returns false when `old` isn't a child.
    @discardableResult
    public func replaceChild(_ old: FileNode, with new: FileNode) -> Bool {
        guard let index = children.firstIndex(where: { $0 === old }) else { return false }
        new.parent = self
        children[index] = new
        let oldFiles = old.isDirectory ? old.fileCount : 1
        let newFiles = new.isDirectory ? new.fileCount : 1
        let oldTally = old.cloudTally
        let newTally = new.cloudTally
        let unreadableChange = new.unreadableContribution - old.unreadableContribution
        var cursor: FileNode? = self
        while let node = cursor {
            node.subtreeCloudTally.subtract(oldTally)
            node.subtreeCloudTally.add(newTally)
            node.unreadableFolderCount = max(0, node.unreadableFolderCount + unreadableChange)
            node.physicalSize = node.physicalSize &- old.physicalSize &+ new.physicalSize
            node.logicalSize = node.logicalSize &- old.logicalSize &+ new.logicalSize
            node.fileCount = max(0, node.fileCount - oldFiles + newFiles)
            node.children.sort(by: Self.listOrder)
            cursor = node.parent
        }
        return true
    }

    /// The node for `path` inside this subtree, found by walking path components from this node's URL.
    public func descendant(atPath path: String) -> FileNode? {
        let base = url.standardizedFileURL.path
        if path == base { return self }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard path.hasPrefix(prefix) else { return nil }
        var node = self
        for component in path.dropFirst(prefix.count).split(separator: "/") {
            guard let next = node.children.first(where: { $0.name == component }) else { return nil }
            node = next
        }
        return node
    }

    /// Depth-first traversal yielding every node in this subtree.
    public func walk(_ visitor: (FileNode) -> Bool) {
        guard visitor(self) else { return }
        for child in children {
            child.walk(visitor)
        }
    }
}

/// Information about a mounted local or external macOS volume.
public struct VolumeInfo: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let url: URL
    public let totalCapacity: UInt64
    public let availableCapacity: UInt64
    public let importantAvailableCapacity: UInt64
    public let isRootVolume: Bool
    public let isRemovable: Bool

    public var usedCapacity: UInt64 {
        totalCapacity > importantAvailableCapacity ? totalCapacity - importantAvailableCapacity : 0
    }

    public var usedFraction: Double {
        guard totalCapacity > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedCapacity) / Double(totalCapacity)))
    }

    public init(
        id: String,
        name: String,
        url: URL,
        totalCapacity: UInt64,
        availableCapacity: UInt64,
        importantAvailableCapacity: UInt64,
        isRootVolume: Bool,
        isRemovable: Bool
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.totalCapacity = totalCapacity
        self.availableCapacity = availableCapacity
        self.importantAvailableCapacity = importantAvailableCapacity
        self.isRootVolume = isRootVolume
        self.isRemovable = isRemovable
    }
}
