import Darwin
import Foundation
import os

/// Live progress snapshot streamed from `ConcurrentScanEngine` to the UI.
public struct ScanProgress: Sendable {
    public let scannedFiles: Int
    public let scannedDirectories: Int
    public let scannedBytes: UInt64
    public let currentPath: String
    public let isComplete: Bool
    public let rootNode: FileNode?
    public let elapsedSeconds: TimeInterval
    /// Mount points met during the scan that were not descended into (see `ScanOptions`).
    public let skippedMounts: [SkippedMount]
    /// IDs of top-level folders whose subtree has been fully scanned. While a scan runs, the live
    /// root's children keep the IDs of the real nodes, so views can tell finished folders apart.
    public let completedTopLevelIDs: Set<UUID>

    public init(
        scannedFiles: Int,
        scannedDirectories: Int,
        scannedBytes: UInt64,
        currentPath: String,
        isComplete: Bool,
        rootNode: FileNode?,
        elapsedSeconds: TimeInterval,
        skippedMounts: [SkippedMount] = [],
        completedTopLevelIDs: Set<UUID> = []
    ) {
        self.scannedFiles = scannedFiles
        self.scannedDirectories = scannedDirectories
        self.scannedBytes = scannedBytes
        self.currentPath = currentPath
        self.isComplete = isComplete
        self.rootNode = rootNode
        self.elapsedSeconds = elapsedSeconds
        self.skippedMounts = skippedMounts
        self.completedTopLevelIDs = completedTopLevelIDs
    }
}

/// High-performance, APFS-aware concurrent disk scanner built on POSIX `opendir` + `fstatat`.
///
/// Key properties:
/// - Measures actual physical disk allocation (`st_blocks * 512`).
/// - Detects macOS `SF_DATALESS` cloud-only placeholders (iCloud Drive, OneDrive, Dropbox) and counts them as 0 local bytes.
/// - Deduplicates hard links via `(st_dev, st_ino)` for files with `st_nlink > 1`.
/// - Avoids macOS APFS firmlink double-counting (`/System/Volumes`, `/Volumes`, `/dev`, `/net`).
/// - Stays on the scanned filesystem by default: network, FUSE and other-volume mount points
///   become unscanned placeholders unless `ScanOptions` allows crossing into them.
/// - Marks folders it isn't allowed to read (`FileNode.isUnreadable`) instead of calling them empty.
public final class ConcurrentScanEngine: Sendable {
    /// Darwin `SF_DATALESS` flag (`0x40000000`) indicating a cloud placeholder with no local blocks.
    private static let sfDatalessFlag: UInt32 = 0x4000_0000

    /// Paths skipped when scanning macOS root `/` to prevent virtual mounts and firmlink recursion loops.
    private static let rootExcludedPaths: Set<String> = [
        "/dev",
        "/net",
        "/home",
        "/Volumes",
        "/System/Volumes"
    ]

    /// Reads a folder's File Provider marker; tests replace it, since real markers can't be set.
    private let cloudMarker: @Sendable (String) -> CloudStorageFolder.Marker

    public init(
        cloudMarker: @escaping @Sendable (String) -> CloudStorageFolder.Marker = CloudStorageFolder.marker(atPath:)
    ) {
        self.cloudMarker = cloudMarker
    }

    /// The startup disk's name as Finder shows it, e.g. "Macintosh HD" unless the user renamed it.
    /// Read each time, so a rename while the app runs is picked up.
    public static var startupDiskName: String {
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeNameKey])
        return values?.volumeLocalizedName ?? values?.volumeName ?? "Macintosh HD"
    }

    /// True for paths a full disk scan of `/` leaves out, such as other drives under `/Volumes`.
    public static func isSkippedByFullDiskScan(_ path: String) -> Bool {
        rootExcludedPaths.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Enumerates mounted local and external volumes with APFS capacity telemetry.
    public static func mountedVolumes() -> [VolumeInfo] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeLocalizedNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsRootFileSystemKey,
            .volumeIsRemovableKey,
            .volumeIsInternalKey,
            .volumeIsLocalKey
        ]

        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else {
            return []
        }

        var volumes: [VolumeInfo] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            guard (values.volumeIsLocal ?? true) else { continue }
            let total = UInt64(max(0, values.volumeTotalCapacity ?? 0))
            guard total > 0 else { continue }
            let available = UInt64(max(0, values.volumeAvailableCapacity ?? 0))
            let importantAvailable = Self.freeSpace(
                available: available,
                important: values.volumeAvailableCapacityForImportantUsage
            )
            let isRoot = values.volumeIsRootFileSystem ?? (url.path == "/")
            let isRemovable = values.volumeIsRemovable ?? false
            let name = values.volumeLocalizedName ?? values.volumeName ?? (isRoot ? startupDiskName : url.lastPathComponent)

            volumes.append(VolumeInfo(
                id: url.standardizedFileURL.path,
                name: name,
                url: url.standardizedFileURL,
                totalCapacity: total,
                availableCapacity: available,
                importantAvailableCapacity: importantAvailable,
                isRootVolume: isRoot,
                isRemovable: isRemovable
            ))
        }

        return volumes.sorted { lhs, rhs in
            if lhs.isRootVolume != rhs.isRootVolume {
                return lhs.isRootVolume
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Free space to show for a volume. "Available for important usage" counts purgeable space on
    /// APFS, but exFAT, FAT and other non-APFS volumes report it as 0, so their plain free space
    /// is used instead.
    public static func freeSpace(available: UInt64, important: Int64?) -> UInt64 {
        if let important, important > 0 { return UInt64(important) }
        return available
    }

    /// Fast synchronous physical size calculation for a single file or directory (used by analyzers & app discovery).
    public static func calculatePhysicalSize(at url: URL) -> (physical: UInt64, logical: UInt64, fileCount: Int, latestModDate: Date?) {
        let path = url.standardizedFileURL.path
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return (0, 0, 0, nil)
        }
        let modDate = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        let mode = st.st_mode & S_IFMT
        if mode != S_IFDIR {
            let isDataless = (st.st_flags & sfDatalessFlag) != 0
            let phys: UInt64 = isDataless ? 0 : UInt64(max(0, st.st_blocks)) * 512
            let log: UInt64 = UInt64(max(0, st.st_size))
            return (phys, log, 1, modDate)
        }

        var seenInodes = Set<InodeKey>()
        var totalPhys: UInt64 = 0
        var totalLog: UInt64 = 0
        var totalFiles = 0
        var newestMod = modDate

        var stack: [String] = [path]
        while let currentDir = stack.popLast() {
            guard let dir = opendir(currentDir) else { continue }
            defer { closedir(dir) }
            let fd = dirfd(dir)

            while let entryPtr = readdir(dir) {
                let name = withUnsafePointer(to: entryPtr.pointee.d_name) { ptr -> String in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }

                var childStat = stat()
                guard fstatat(fd, name, &childStat, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                let childMode = childStat.st_mode & S_IFMT

                if childMode == S_IFDIR {
                    let childPath = currentDir == "/" ? "/\(name)" : "\(currentDir)/\(name)"
                    stack.append(childPath)
                } else if childMode == S_IFREG {
                    let isDataless = (childStat.st_flags & sfDatalessFlag) != 0
                    if childStat.st_nlink > 1 {
                        let key = InodeKey(dev: childStat.st_dev, ino: childStat.st_ino)
                        if !seenInodes.insert(key).inserted {
                            continue
                        }
                    }
                    let phys: UInt64 = isDataless ? 0 : UInt64(max(0, childStat.st_blocks)) * 512
                    totalPhys &+= phys
                    totalLog &+= UInt64(max(0, childStat.st_size))
                    totalFiles += 1
                    let childMod = Date(timeIntervalSince1970: TimeInterval(childStat.st_mtimespec.tv_sec))
                    if childMod > newestMod {
                        newestMod = childMod
                    }
                }
            }
        }

        return (totalPhys, totalLog, totalFiles, newestMod)
    }

    /// Streams live scan progress and finishes with a finalized `FileNode` tree rooted at `targetURL`.
    public func scan(
        url targetURL: URL,
        options: ScanOptions = .default,
        selection: LocationSelection? = nil,
        maxConcurrency: Int = max(4, ProcessInfo.processInfo.activeProcessorCount)
    ) -> AsyncThrowingStream<ScanProgress, Error> {
        let standardized = targetURL.standardizedFileURL
        let cloudMarker = self.cloudMarker
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                let startTime = Date()
                let state = ScanSharedState()
                let isSystemRoot = standardized.path == "/"
                let boundary = MountBoundary.forScan(
                    rootPath: standardized.path,
                    isSystemRoot: isSystemRoot,
                    options: options,
                    selection: selection,
                    cloudMarker: cloudMarker
                )
                var rootStat = stat()
                let rootDevice: dev_t = stat(standardized.path, &rootStat) == 0
                    ? rootStat.st_dev
                    : (boundary.rootDevices.first ?? 0)

                let rootName = isSystemRoot ? Self.startupDiskName : standardized.lastPathComponent
                let rootNode = FileNode(
                    name: rootName,
                    isDirectory: true,
                    rootBaseURL: standardized
                )

                // Read immediate top-level entries to fan out across worker tasks
                let rootRead = Self.readDirectoryEntries(
                    atPath: standardized.path,
                    device: rootDevice,
                    isSystemRoot: isSystemRoot,
                    boundary: boundary
                )
                rootNode.isUnreadable = rootRead.accessDenied
                guard let topEntries = rootRead.entries else {
                    continuation.yield(ScanProgress(
                        scannedFiles: 0,
                        scannedDirectories: 1,
                        scannedBytes: 0,
                        currentPath: standardized.path,
                        isComplete: true,
                        rootNode: rootNode,
                        elapsedSeconds: Date().timeIntervalSince(startTime)
                    ))
                    continuation.finish()
                    return
                }

                var directChildNodes: [FileNode] = []
                var initialWork: [DirectoryWorkQueue.Item] = []
                var topLevelIndexByID: [UUID: Int] = [:]

                for entry in topEntries {
                    if Task.isCancelled {
                        continuation.finish(throwing: CancellationError())
                        return
                    }
                    let modDate = entry.hasStat
                        ? Date(timeIntervalSince1970: TimeInterval(entry.stat.st_mtimespec.tv_sec))
                        : nil
                    if let mount = entry.unscannedMount {
                        directChildNodes.append(FileNode(
                            name: entry.name,
                            isDirectory: true,
                            modificationDate: modDate,
                            unscannedMount: mount.kind,
                            parent: rootNode
                        ))
                        state.recordSkippedMount(mount)
                    } else if entry.isDirectory {
                        let dirNode = FileNode(
                            name: entry.name,
                            isDirectory: true,
                            modificationDate: modDate,
                            parent: rootNode
                        )
                        directChildNodes.append(dirNode)
                        topLevelIndexByID[dirNode.id] = initialWork.count
                        if let crossing = entry.crossing {
                            state.recordCrossing(crossing, node: dirNode)
                        }
                        initialWork.append(DirectoryWorkQueue.Item(
                            path: entry.fullPath,
                            node: dirNode,
                            device: entry.stat.st_dev,
                            topLevelIndex: initialWork.count,
                            location: entry.crossing
                        ))
                    } else if entry.isRegularFile {
                        let isDataless = (entry.stat.st_flags & Self.sfDatalessFlag) != 0
                        var phys: UInt64 = isDataless ? 0 : UInt64(max(0, entry.stat.st_blocks)) * 512
                        let log: UInt64 = UInt64(max(0, entry.stat.st_size))
                        if entry.stat.st_nlink > 1 {
                            let key = InodeKey(dev: entry.stat.st_dev, ino: entry.stat.st_ino)
                            if !state.markInodeSeen(key) {
                                phys = 0
                            }
                        }
                        let fileNode = FileNode(
                            name: entry.name,
                            isDirectory: false,
                            physicalSize: phys,
                            logicalSize: log,
                            fileCount: 1,
                            modificationDate: modDate,
                            isCloudPlaceholder: isDataless,
                            parent: rootNode
                        )
                        directChildNodes.append(fileNode)
                        state.addFileStats(bytes: phys, path: entry.fullPath)
                    }
                }

                rootNode.children = directChildNodes
                state.configureTopLevel(ids: initialWork.map { $0.node.id })
                let topLevelIndexes = topLevelIndexByID

                // Periodic progress emitter while workers run
                let progressTask = Task.detached(priority: .utility) {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(90))
                        if Task.isCancelled { break }
                        let snap = state.snapshot()
                        let topLevel = state.topLevelTotals()
                        // Lightweight top-level snapshot for the live map. Workers never write these
                        // copies; live folder sizes come from the locked per-folder totals.
                        let liveRoot = FileNode(
                            name: rootNode.name,
                            isDirectory: true,
                            physicalSize: snap.bytes,
                            logicalSize: snap.bytes,
                            fileCount: snap.files,
                            isUnreadable: rootNode.isUnreadable,
                            unreadableFolderCount: topLevel.reduce(0) {
                                $0 + ($1.isUnreadable ? 1 : $1.unreadableInside)
                            },
                            rootBaseURL: standardized
                        )
                        liveRoot.children = directChildNodes
                            .map { child in
                                let totals = topLevelIndexes[child.id].map { topLevel[$0] }
                                return FileNode(
                                    id: child.id,
                                    name: child.name,
                                    isDirectory: child.isDirectory,
                                    physicalSize: totals?.bytes ?? child.physicalSize,
                                    logicalSize: totals?.bytes ?? child.logicalSize,
                                    fileCount: totals?.files ?? child.fileCount,
                                    modificationDate: child.modificationDate,
                                    category: child.category,
                                    isCloudPlaceholder: child.isCloudPlaceholder,
                                    unscannedMount: child.unscannedMount,
                                    isUnreadable: totals?.isUnreadable ?? false,
                                    unreadableFolderCount: totals?.unreadableInside ?? 0,
                                    isAwaitingScan: totals.map { !$0.hasBeenOpened } ?? false,
                                    parent: liveRoot
                                )
                            }
                            .sorted(by: FileNode.listOrder)

                        continuation.yield(ScanProgress(
                            scannedFiles: snap.files,
                            scannedDirectories: snap.dirs,
                            scannedBytes: snap.bytes,
                            currentPath: snap.currentPath,
                            isComplete: false,
                            rootNode: liveRoot,
                            elapsedSeconds: Date().timeIntervalSince(startTime),
                            skippedMounts: state.skippedMounts(),
                            completedTopLevelIDs: state.completedTopLevelIDs()
                        ))
                    }
                }

                // Every worker pulls directories from one shared queue, so a single huge folder
                // (such as /Users) is spread across all of them. Workers are plain threads: they
                // block in readdir/fstatat, which must not tie up Swift's cooperative thread pool.
                let queue = DirectoryWorkQueue()
                queue.push(initialWork)
                let workerCount = max(1, maxConcurrency)
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        let group = DispatchGroup()
                        for _ in 0..<workerCount {
                            group.enter()
                            let worker = Thread {
                                Self.runWorker(queue: queue, isSystemRoot: isSystemRoot, boundary: boundary, state: state)
                                group.leave()
                            }
                            worker.name = "GoClean scan worker"
                            worker.qualityOfService = .userInitiated
                            worker.start()
                        }
                        group.notify(queue: .global(qos: .userInitiated)) {
                            done.resume()
                        }
                    }
                } onCancel: {
                    queue.cancel()
                }

                if queue.isCancelled || Task.isCancelled {
                    progressTask.cancel()
                    continuation.finish(throwing: CancellationError())
                    return
                }

                progressTask.cancel()
                Self.dropLocationsSwitchedOff(state: state, boundary: boundary)
                rootNode.finalizeTree()
                let finalSnap = state.snapshot()

                continuation.yield(ScanProgress(
                    scannedFiles: rootNode.fileCount,
                    scannedDirectories: finalSnap.dirs + 1,
                    scannedBytes: rootNode.physicalSize,
                    currentPath: standardized.path,
                    isComplete: true,
                    rootNode: rootNode,
                    elapsedSeconds: Date().timeIntervalSince(startTime),
                    skippedMounts: state.skippedMounts(),
                    completedTopLevelIDs: state.completedTopLevelIDs()
                ))
                continuation.finish()
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Private POSIX Helpers

    private struct DirectoryEntry {
        let name: String
        let fullPath: String
        let stat: stat
        let isDirectory: Bool
        let isRegularFile: Bool
        /// False when the entry was skipped as a known mount point without being stat'ed.
        let hasStat: Bool
        let unscannedMount: SkippedMount?
        /// Set when this folder is a cloud storage folder or mount point the scan goes into.
        var crossing: Crossing? = nil
    }

    /// A cloud storage folder or mount point the scan went into, because the settings or the
    /// location's own switch include it.
    struct Crossing: Sendable {
        let path: String
        let kind: MountKind
        let fsType: String?
    }

    private enum EntryInspection {
        case ignore
        /// The entry's own details couldn't be read for lack of permission.
        case accessDenied
        case unscannedMount(SkippedMount, stat: stat?)
        case directory(stat, crossing: Crossing?)
        case regularFile(stat)
    }

    private struct InodeKey: Hashable, Sendable {
        let dev: dev_t
        let ino: ino_t
    }

    private final class ScanSharedState: @unchecked Sendable {
        struct Counters {
            var files: Int = 0
            var dirs: Int = 0
            var bytes: UInt64 = 0
            var currentPath: String = ""
        }

        private let counterLock = OSAllocatedUnfairLock(initialState: Counters())
        private let inodeLock = OSAllocatedUnfairLock(initialState: Set<InodeKey>())
        private let mountLock = OSAllocatedUnfairLock(initialState: [SkippedMount]())
        private let crossingLock = OSAllocatedUnfairLock(initialState: [(Crossing, FileNode)]())

        func recordCrossing(_ crossing: Crossing, node: FileNode) {
            crossingLock.withLock { $0.append((crossing, node)) }
        }

        func crossings() -> [(Crossing, FileNode)] {
            crossingLock.withLock { $0 }
        }

        func recordSkippedMount(_ mount: SkippedMount) {
            mountLock.withLock { $0.append(mount) }
        }

        func skippedMounts() -> [SkippedMount] {
            mountLock.withLock { $0 }.sorted { $0.path < $1.path }
        }

        struct TopLevelTotals {
            let id: UUID
            var bytes: UInt64 = 0
            var files = 0
            /// Directories of this folder queued or being read; zero means the folder is done.
            var pendingDirectories = 1
            /// The scan has got to the folder itself, whether or not it could be read.
            var hasBeenOpened = false
            /// The folder itself couldn't be read.
            var isUnreadable = false
            /// Folders inside it that couldn't be read.
            var unreadableInside = 0
        }

        private let topLevelLock = OSAllocatedUnfairLock(initialState: [TopLevelTotals]())

        func configureTopLevel(ids: [UUID]) {
            topLevelLock.withLock { $0 = ids.map { TopLevelTotals(id: $0) } }
        }

        /// Records a directory the scan wasn't allowed to read, for the live map.
        func recordUnreadable(topLevelIndex: Int, node: FileNode) {
            topLevelLock.withLock { totals in
                if totals[topLevelIndex].id == node.id {
                    totals[topLevelIndex].isUnreadable = true
                } else {
                    totals[topLevelIndex].unreadableInside += 1
                }
            }
        }

        /// Records one directory read: its direct file sizes, and the subfolders it queued.
        func finishDirectory(topLevelIndex: Int, bytes: UInt64, files: Int, newSubdirectories: Int) {
            topLevelLock.withLock { totals in
                totals[topLevelIndex].bytes &+= bytes
                totals[topLevelIndex].files += files
                totals[topLevelIndex].pendingDirectories += newSubdirectories - 1
                // The folder itself is always the first of its directories to be read.
                totals[topLevelIndex].hasBeenOpened = true
            }
        }

        /// Records a directory taken off the queue without being read. A top-level folder skipped
        /// like this keeps counting as not opened, so it can't be staged.
        func skipDirectory(topLevelIndex: Int) {
            topLevelLock.withLock { $0[topLevelIndex].pendingDirectories -= 1 }
        }

        func topLevelTotals() -> [TopLevelTotals] {
            topLevelLock.withLock { $0 }
        }

        func completedTopLevelIDs() -> Set<UUID> {
            topLevelLock.withLock { totals in
                Set(totals.lazy.filter { $0.pendingDirectories == 0 }.map(\.id))
            }
        }

        func markInodeSeen(_ key: InodeKey) -> Bool {
            inodeLock.withLock { set in
                set.insert(key).inserted
            }
        }

        func addFileStats(bytes: UInt64, path: String) {
            counterLock.withLock { c in
                c.files += 1
                c.bytes &+= bytes
                c.currentPath = path
            }
        }

        func addBatchStats(files: Int, dirs: Int, bytes: UInt64, path: String) {
            counterLock.withLock { c in
                c.files += files
                c.dirs += dirs
                c.bytes &+= bytes
                c.currentPath = path
            }
        }

        func snapshot() -> Counters {
            counterLock.withLock { $0 }
        }
    }

    /// Classifies one directory entry: root exclusions, mount boundaries, then file type.
    private static func inspectEntry(
        dirFD: Int32,
        name: String,
        fullPath: String,
        parentDevice: dev_t,
        isSystemRoot: Bool,
        boundary: MountBoundary
    ) -> EntryInspection {
        if isSystemRoot && rootExcludedPaths.contains(fullPath) {
            return .ignore
        }
        // A known mount point that won't be crossed is never stat'ed: a hung network mount would block.
        if case let .skip(kind, fsType) = boundary.decisionBeforeStat(path: fullPath) {
            return .unscannedMount(SkippedMount(path: fullPath, kind: kind, fsType: fsType), stat: nil)
        }

        var st = stat()
        guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            return isAccessDenied(errno) ? .accessDenied : .ignore
        }
        switch st.st_mode & S_IFMT {
        case S_IFDIR:
            let decision = boundary.decisionAfterStat(
                path: fullPath,
                device: st.st_dev,
                parentDevice: parentDevice,
                mountInfo: { MountInfo.containing(path: fullPath) }
            )
            if case let .skip(kind, fsType) = decision {
                return .unscannedMount(SkippedMount(path: fullPath, kind: kind, fsType: fsType), stat: st)
            }
            return .directory(st, crossing: crossing(
                path: fullPath, device: st.st_dev, parentDevice: parentDevice, boundary: boundary
            ))
        case S_IFREG:
            return .regularFile(st)
        default:
            // Symbolic links (loops, double-counting), devices, sockets and FIFOs are skipped.
            return .ignore
        }
    }

    /// The location a folder the scan descends into starts, if it is a cloud storage folder or
    /// another filesystem's mount point.
    private static func crossing(path: String, device: dev_t, parentDevice: dev_t, boundary: MountBoundary) -> Crossing? {
        if boundary.isProviderFolder(path: path) {
            return Crossing(path: path, kind: .cloudStorage, fsType: nil)
        }
        guard !boundary.isSameFilesystem(device, parentDevice) else { return nil }
        let mount = boundary.table.mount(atPath: path) ?? MountInfo.containing(path: path)
        return Crossing(path: path, kind: MountBoundary.kind(of: mount), fsType: mount?.fsType)
    }

    /// Swaps each location switched off while the scan ran for a not-scanned placeholder, the way
    /// the scan would have left it had it been off from the start.
    private static func dropLocationsSwitchedOff(state: ScanSharedState, boundary: MountBoundary) {
        var dropped: [String] = []
        for (crossing, node) in state.crossings().sorted(by: { $0.0.path.count < $1.0.path.count }) {
            guard !boundary.crosses(into: crossing.kind, path: crossing.path),
                  !dropped.contains(where: { crossing.path.hasPrefix($0 + "/") }),
                  let parent = node.parent,
                  let index = parent.children.firstIndex(where: { $0 === node }) else { continue }
            parent.children[index] = FileNode(
                name: node.name,
                isDirectory: true,
                modificationDate: node.modificationDate,
                unscannedMount: crossing.kind,
                parent: parent
            )
            dropped.append(crossing.path)
            state.recordSkippedMount(SkippedMount(path: crossing.path, kind: crossing.kind, fsType: crossing.fsType))
        }
    }

    private static func entryName(_ entryPtr: UnsafeMutablePointer<dirent>) -> String {
        withUnsafePointer(to: entryPtr.pointee.d_name) { ptr -> String in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                String(cString: $0)
            }
        }
    }

    /// Whether a failed call was refused for lack of permission, rather than the item having gone.
    private static func isAccessDenied(_ code: Int32) -> Bool {
        code == EACCES || code == EPERM
    }

    /// The entries of a scan's root folder, or nil if it couldn't be opened. `accessDenied` is set
    /// when that, or every entry in it, was refused for lack of permission.
    private static func readDirectoryEntries(
        atPath path: String,
        device: dev_t,
        isSystemRoot: Bool,
        boundary: MountBoundary
    ) -> (entries: [DirectoryEntry]?, accessDenied: Bool) {
        guard let dir = opendir(path) else { return (nil, isAccessDenied(errno)) }
        defer { closedir(dir) }
        let fd = dirfd(dir)

        var entries: [DirectoryEntry] = []
        var deniedEntries = false
        while let entryPtr = readdir(dir) {
            let name = entryName(entryPtr)
            if name == "." || name == ".." { continue }

            let fullPath = path == "/" ? "/\(name)" : "\(path)/\(name)"
            switch inspectEntry(
                dirFD: fd,
                name: name,
                fullPath: fullPath,
                parentDevice: device,
                isSystemRoot: isSystemRoot,
                boundary: boundary
            ) {
            case .ignore:
                continue
            case .accessDenied:
                deniedEntries = true
            case let .unscannedMount(mount, st):
                entries.append(DirectoryEntry(
                    name: name, fullPath: fullPath, stat: st ?? stat(),
                    isDirectory: true, isRegularFile: false,
                    hasStat: st != nil, unscannedMount: mount
                ))
            case let .directory(st, crossing):
                entries.append(DirectoryEntry(
                    name: name, fullPath: fullPath, stat: st,
                    isDirectory: true, isRegularFile: false,
                    hasStat: true, unscannedMount: nil, crossing: crossing
                ))
            case let .regularFile(st):
                entries.append(DirectoryEntry(
                    name: name, fullPath: fullPath, stat: st,
                    isDirectory: false, isRegularFile: true,
                    hasStat: true, unscannedMount: nil
                ))
            }
        }
        return (entries, deniedEntries && entries.isEmpty)
    }

    /// One scan worker: takes directories off the shared queue until the walk is finished or cancelled.
    private static func runWorker(
        queue: DirectoryWorkQueue,
        isSystemRoot: Bool,
        boundary: MountBoundary,
        state: ScanSharedState
    ) {
        var batchFiles = 0
        var batchDirs = 0
        var batchBytes: UInt64 = 0
        var lastPath = ""

        while let item = queue.pop() {
            // A location switched off mid-scan isn't read any further; the scan drops it at the end.
            if let location = item.location, !boundary.crosses(into: location.kind, path: location.path) {
                state.skipDirectory(topLevelIndex: item.topLevelIndex)
                queue.finishedOne()
                continue
            }
            let result = readDirectory(item, isSystemRoot: isSystemRoot, boundary: boundary, state: state)
            item.node.children = result.children
            if result.accessDenied {
                item.node.isUnreadable = true
                state.recordUnreadable(topLevelIndex: item.topLevelIndex, node: item.node)
            }
            // Queue the subfolders before marking this one finished, so the queue never looks empty
            // while work remains.
            queue.push(result.subdirectories)
            state.finishDirectory(
                topLevelIndex: item.topLevelIndex,
                bytes: result.bytes,
                files: result.files,
                newSubdirectories: result.subdirectories.count
            )
            queue.finishedOne()

            batchFiles += result.files
            batchDirs += 1
            batchBytes &+= result.bytes
            lastPath = item.path
            if batchDirs >= 32 || batchFiles >= 500 {
                state.addBatchStats(files: batchFiles, dirs: batchDirs, bytes: batchBytes, path: lastPath)
                batchFiles = 0
                batchDirs = 0
                batchBytes = 0
            }
        }

        if batchFiles > 0 || batchDirs > 0 {
            state.addBatchStats(files: batchFiles, dirs: batchDirs, bytes: batchBytes, path: lastPath)
        }
    }

    private struct DirectoryReadResult {
        var children: [FileNode] = []
        var subdirectories: [DirectoryWorkQueue.Item] = []
        var bytes: UInt64 = 0
        var files = 0
        /// The directory, or every entry in it, was refused for lack of permission.
        var accessDenied = false
    }

    /// Reads one directory: child nodes for its files, folders and unscanned mounts, plus work items
    /// for the folders to descend into. Sizes are aggregated later by `finalizeTree()`.
    private static func readDirectory(
        _ item: DirectoryWorkQueue.Item,
        isSystemRoot: Bool,
        boundary: MountBoundary,
        state: ScanSharedState
    ) -> DirectoryReadResult {
        var result = DirectoryReadResult()
        guard let dir = opendir(item.path) else {
            result.accessDenied = isAccessDenied(errno)
            return result
        }
        defer { closedir(dir) }
        let fd = dirfd(dir)

        var deniedEntries = false
        while let entryPtr = readdir(dir) {
            let name = entryName(entryPtr)
            if name == "." || name == ".." { continue }

            let childPath = item.path == "/" ? "/\(name)" : "\(item.path)/\(name)"
            switch inspectEntry(
                dirFD: fd,
                name: name,
                fullPath: childPath,
                parentDevice: item.device,
                isSystemRoot: isSystemRoot,
                boundary: boundary
            ) {
            case .ignore:
                continue

            case .accessDenied:
                // A folder that can be listed but not entered refuses every entry's details.
                deniedEntries = true

            case let .unscannedMount(mount, st):
                let modDate = st.map { Date(timeIntervalSince1970: TimeInterval($0.st_mtimespec.tv_sec)) }
                result.children.append(FileNode(
                    name: name,
                    isDirectory: true,
                    modificationDate: modDate,
                    unscannedMount: mount.kind,
                    parent: item.node
                ))
                state.recordSkippedMount(mount)

            case let .directory(st, crossing):
                let modDate = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                let childDir = FileNode(
                    name: name,
                    isDirectory: true,
                    modificationDate: modDate,
                    parent: item.node
                )
                if let crossing {
                    state.recordCrossing(crossing, node: childDir)
                }
                result.children.append(childDir)
                result.subdirectories.append(DirectoryWorkQueue.Item(
                    path: childPath,
                    node: childDir,
                    device: st.st_dev,
                    topLevelIndex: item.topLevelIndex,
                    location: crossing ?? item.location
                ))

            case let .regularFile(st):
                let modDate = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                let isDataless = (st.st_flags & sfDatalessFlag) != 0
                var phys: UInt64 = isDataless ? 0 : UInt64(max(0, st.st_blocks)) * 512
                let log: UInt64 = UInt64(max(0, st.st_size))

                if st.st_nlink > 1 {
                    let key = InodeKey(dev: st.st_dev, ino: st.st_ino)
                    if !state.markInodeSeen(key) {
                        phys = 0
                    }
                }

                result.children.append(FileNode(
                    name: name,
                    isDirectory: false,
                    physicalSize: phys,
                    logicalSize: log,
                    fileCount: 1,
                    modificationDate: modDate,
                    isCloudPlaceholder: isDataless,
                    parent: item.node
                ))
                result.bytes &+= phys
                result.files += 1
            }
        }
        result.accessDenied = deniedEntries && result.children.isEmpty
        return result
    }
}

/// LIFO queue of directories still to read, shared by the scan's worker threads.
///
/// `outstanding` counts directories queued or being read; the walk is over when it reaches zero.
private final class DirectoryWorkQueue: @unchecked Sendable {
    struct Item {
        let path: String
        let node: FileNode
        let device: dev_t
        /// Index of the top-level folder this directory belongs to, for per-folder progress.
        let topLevelIndex: Int
        /// The innermost cloud storage folder or mount point this directory is inside, if any.
        var location: ConcurrentScanEngine.Crossing? = nil
    }

    private let condition = NSCondition()
    private var stack: [Item] = []
    private var outstanding = 0
    private var waiting = 0
    private var cancelled = false

    func push(_ items: [Item]) {
        guard !items.isEmpty else { return }
        condition.lock()
        stack.append(contentsOf: items)
        outstanding += items.count
        for _ in 0..<min(items.count, waiting) {
            condition.signal()
        }
        condition.unlock()
    }

    /// The next directory to read, or nil once everything is read or the scan was cancelled.
    func pop() -> Item? {
        condition.lock()
        defer { condition.unlock() }
        while stack.isEmpty && outstanding > 0 && !cancelled {
            waiting += 1
            condition.wait()
            waiting -= 1
        }
        guard !cancelled, let item = stack.popLast() else { return nil }
        return item
    }

    func finishedOne() {
        condition.lock()
        outstanding -= 1
        if outstanding == 0 {
            condition.broadcast()
        }
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }

    var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }
}

