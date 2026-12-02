import Darwin
import Foundation

/// Finds large videos, audio, raw photos, archives, and oversized files above a configurable byte threshold.
public struct LargeMediaAnalyzer: Sendable {
    public static let videoExtensions: Set<String> = [
        "mov", "mp4", "mkv", "avi", "m4v", "webm", "flv", "wmv", "mts", "m2ts", "mpg", "mpeg", "ts", "r3d", "braw", "prores"
    ]
    public static let audioExtensions: Set<String> = [
        "wav", "flac", "aiff", "aif", "mp3", "m4a", "aac", "ogg", "alac"
    ]
    public static let imageExtensions: Set<String> = [
        "raw", "cr2", "cr3", "nef", "arw", "dng", "psd", "psb", "tiff", "tif", "heic", "png", "jpg", "jpeg", "exr"
    ]
    public static let archiveExtensions: Set<String> = [
        "zip", "tar", "gz", "tgz", "7z", "rar", "dmg", "iso", "img", "sparsebundle", "sparseimage", "qcow2", "vmdk"
    ]

    private let rootDirectory: URL
    private let homeDirectory: URL

    public init(
        rootDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.homeDirectory = homeDirectory.standardizedFileURL
    }

    public static func classifyMediaKind(fileName: String) -> LargeMediaKind {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if imageExtensions.contains(ext) { return .image }
        if archiveExtensions.contains(ext) { return .archive }
        return .other
    }

    /// Large files under `rootDirectory`, biggest first. Searches `existingTree` (the Disk Map's
    /// results) when given; otherwise scans with the normal scan engine first, which follows
    /// `scanOptions` (cloud storage, network shares, other volumes) and reports the number of files
    /// scanned so far through `progress`.
    public func analyze(
        existingTree: FileNode? = nil,
        minimumBytes: UInt64 = 50 * 1024 * 1024,
        videosOnly: Bool = false,
        includeSystemFiles: Bool = false,
        scanOptions: ScanOptions = .default,
        progress: (@Sendable (Int) -> Void)? = nil
    ) async -> [CleanupItem] {
        var tree = existingTree
        if tree == nil {
            do {
                for try await update in ConcurrentScanEngine().scan(url: rootDirectory, options: scanOptions) {
                    progress?(update.scannedFiles)
                    if update.isComplete { tree = update.rootNode }
                }
            } catch {
                return []
            }
        }
        guard let tree, !Task.isCancelled else { return [] }
        let homeDirectory = homeDirectory
        return await Task.detached(priority: .userInitiated) {
            Self.largeFiles(
                in: tree,
                home: homeDirectory,
                minimumBytes: minimumBytes,
                videosOnly: videosOnly,
                includeSystemFiles: includeSystemFiles
            )
        }.value
    }

    private static func largeFiles(
        in tree: FileNode,
        home homeDirectory: URL,
        minimumBytes: UInt64,
        videosOnly: Bool,
        includeSystemFiles: Bool
    ) -> [CleanupItem] {
        let classifier = FileSafetyClassifier(homeDirectory: homeDirectory)
        var items: [CleanupItem] = []
        tree.walk { node in
            let nodeURL = node.url
            if node.isDirectory {
                if node.name == ".Trash" || node.name == ".git" || node.name == "node_modules" {
                    return false
                }
                if !includeSystemFiles {
                    if node.name.hasSuffix(".app") || node.name.hasSuffix(".framework") ||
                        node.name.hasSuffix(".bundle") || node.name.hasSuffix(".photoslibrary") ||
                        node.name.hasSuffix(".kext") || node.name == "CoreSimulator" ||
                        classifier.isSystemOrProtectedPath(nodeURL) ||
                        classifier.isInsideUserLibrary(nodeURL) ||
                        nodeURL.standardizedFileURL.path == "\(homeDirectory.path)/Library" ||
                        nodeURL.standardizedFileURL.path == "/Library" {
                        return false
                    }
                }
                // Prune entire subtrees smaller than threshold
                return node.physicalSize >= minimumBytes
            }
            guard !node.isCloudPlaceholder, node.physicalSize >= minimumBytes else { return false }

            let isSystem = classifier.isSystemOrProtectedPath(nodeURL) || classifier.isInsideUserLibrary(nodeURL)
            if !includeSystemFiles && isSystem {
                return false
            }

            let kind = Self.classifyMediaKind(fileName: node.name)
            if videosOnly && kind != .video { return false }

            let defaultConf: ConfidenceLevel
            let defaultReason: String
            if isSystem {
                defaultConf = .danger
                defaultReason = "System or Library file — do not remove unless you know its purpose."
            } else if kind == .archive && nodeURL.path.contains("/Downloads/") {
                defaultConf = .high
                defaultReason = "Safe to clean: downloaded archive/installer in Downloads."
            } else if kind == .video {
                defaultConf = .high
                defaultReason = "User video file (no system impact). Preview before moving to Trash."
            } else {
                defaultConf = .review
                defaultReason = "Large user \(kind.rawValue.lowercased()) occupying significant local storage."
            }

            let evaluated = classifier.classify(
                url: nodeURL,
                defaultConfidence: defaultConf,
                defaultRationale: defaultReason
            )

            items.append(CleanupItem(
                url: nodeURL,
                displayName: node.name,
                subtitle: nodeURL.deletingLastPathComponent().path,
                size: node.physicalSize,
                bucket: .largeMedia,
                confidence: evaluated.confidence,
                rationale: evaluated.rationale,
                lastModified: node.modificationDate,
                tag: kind.rawValue,
                isDirectory: false
            ))
            return false
        }
        return items.sorted { $0.size > $1.size }
    }
}
