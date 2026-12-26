import AppKit
import Foundation
import GoCleanCore
import Observation

/// Left sidebar navigation destinations.
public enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case overview = "Overview"
    case diskMap = "Disk Map"
    case orphanedAppData = "Orphaned App Data"
    case devAndAppCaches = "Dev & App Caches"
    case dumpAndJunk = "Dump & System Junk"
    case largeMedia = "Large Videos & Media"
    case duplicates = "Duplicate Files"
    case applications = "Applications"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .diskMap: return "circle.hexagongrid.circle.fill"
        case .orphanedAppData: return "app.dashed"
        case .devAndAppCaches: return "hammer.circle.fill"
        case .dumpAndJunk: return "doc.badge.gearshape.fill"
        case .largeMedia: return "film.stack.fill"
        case .duplicates: return "square.on.square.dashed"
        case .applications: return "square.grid.2x2.fill"
        }
    }

    public var accentColorName: String { rawValue }
}

/// Visualization modes supported inside the Disk Map view.
public enum DiskMapViewMode: String, CaseIterable, Identifiable {
    case orbital = "Orbital Map"
    case treemap = "Treemap"
    case list = "Tree List"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .orbital: return "sun.max.circle.fill"
        case .treemap: return "rectangle.3.group.fill"
        case .list: return "list.bullet.indent"
        }
    }
}

/// Root `@Observable` state coordinator driving GoClean's UI and background engines.
@MainActor
@Observable
public final class AppViewModel {
    // MARK: - Navigation & Environment
    public var selectedSection: SidebarSection = .overview
    public var volumes: [VolumeInfo] = []
    public var hasFullDiskAccess: Bool = false
    public var showFullDiskAccessSheet: Bool = false
    public var appearance: AppAppearance = {
        if let saved = UserDefaults.standard.string(forKey: "GoClean.appearance"),
           let parsed = AppAppearance(rawValue: saved) {
            return parsed
        }
        return .system
    }() {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: "GoClean.appearance")
            applyAppearance()
        }
    }

    public func applyAppearance() {
        let targetAppearance = appearance.nsAppearance
        NSApp?.appearance = targetAppearance
        // Clear any per-window overrides so titlebar, toolbar, sidebar, and SwiftUI stay 100% synced
        for window in NSApp?.windows ?? [] {
            window.appearance = targetAppearance
            window.invalidateShadow()
        }
    }

    // MARK: - Disk Scanner & Orbital Map State
    public var scanTargetURL: URL = FileManager.default.homeDirectoryForCurrentUser
    public var isScanningDisk: Bool = false
    public var scanProgress: ScanProgress?
    public var rootNode: FileNode?
    public var currentZoomNode: FileNode?
    /// Folders the map showed before the current one, most recent last, for the Back button.
    private var zoomHistory: [FileNode] = []
    private static let maxZoomHistory = 100
    /// The map item under the pointer. Writes are ignored while the pointer is over the Collector,
    /// so the map underneath an expanded Collector doesn't light up.
    public var hoveredNodeID: UUID? {
        get { hoveredNodeStorage }
        set {
            let value = isPointerOverCollector ? nil : newValue
            if hoveredNodeStorage != value { hoveredNodeStorage = value }
        }
    }
    private var hoveredNodeStorage: UUID?
    /// True while the pointer is over the Collector dock or its expanded queue. Set with
    /// `setPointerOverCollector(_:)`.
    public private(set) var isPointerOverCollector: Bool = false

    public func setPointerOverCollector(_ isOver: Bool) {
        if isOver { hoveredNodeStorage = nil }
        if isPointerOverCollector != isOver { isPointerOverCollector = isOver }
    }
    public var selectedNodeID: UUID?
    public var diskMapMode: DiskMapViewMode = .orbital
    public var scanErrorMessage: String?
    /// Mount points the last disk scan met but did not walk into.
    public var skippedMounts: [SkippedMount] = []
    /// Lets disk scans walk into network shares and FUSE/cloud mounts, which can be huge and slow.
    public var includeNetworkMounts: Bool = UserDefaults.standard.bool(forKey: "GoClean.includeNetworkMounts") {
        didSet {
            UserDefaults.standard.set(includeNetworkMounts, forKey: "GoClean.includeNetworkMounts")
        }
    }

    /// Cloud storage folders (`~/Library/CloudStorage/<provider>`) and mount points the user chose to
    /// include in every scan. The others are discovered and listed as not scanned. (The defaults key
    /// predates mount points.)
    public var includedLocations: Set<String> = Set(
        UserDefaults.standard.stringArray(forKey: "GoClean.includedCloudFolders") ?? []
    ) {
        didSet {
            UserDefaults.standard.set(includedLocations.sorted(), forKey: "GoClean.includedCloudFolders")
        }
    }
    /// Cloud storage providers found inside the current scan's folder, as Finder lists them under Locations.
    public var cloudFolders: [CloudStorageFolder] = []
    /// Network shares, FUSE mounts and other volumes mounted inside the current scan's folder.
    public var mountLocations: [MountLocation] = []
    /// The not-scanned folder currently being scanned into the existing results, if any.
    public var scanningMountPath: String?
    /// Bumped whenever a scanned folder is grafted into the tree, so views showing sizes refresh.
    public var treeRevision = 0

    private var currentScanOptions: ScanOptions {
        ScanOptions(
            includeNetworkAndFUSEMounts: includeNetworkMounts,
            includedLocations: includedLocations
        )
    }

    /// Briefly true after a folder click was held back because a scan is running.
    public var showScanClickHint: Bool = false
    @ObservationIgnored private var scanClickHintGeneration = 0

    /// The running scan's included locations; switches flipped mid-scan update it.
    @ObservationIgnored private var liveSelection: LocationSelection?
    /// Locations switched on mid-scan that the scan had already passed, tried after it finishes.
    @ObservationIgnored private var attemptedFollowUpScans: Set<String> = []

    private var diskScanTask: Task<Void, Never>?
    /// Bumped by every scan start and Stop, so a superseded scan's task leaves the state alone.
    @ObservationIgnored private var scanGeneration = 0

    // MARK: - Smart Cleanup Buckets State
    public var orphanGroups: [OrphanAppGroup] = []
    public var isScanningOrphans: Bool = false
    public var hasScannedOrphans: Bool = false

    public var devCacheItems: [CleanupItem] = []
    /// Not counted as reclaimable: some are in use, and others hold caches already listed above.
    public var homeDotfolders: [HomeDotfolder] = []
    public var isScanningDevCaches: Bool = false
    public var hasScannedDevCaches: Bool = false

    public var dumpJunkItems: [CleanupItem] = []
    public var isScanningDumps: Bool = false
    public var hasScannedDumps: Bool = false

    public var largeMediaItems: [CleanupItem] = []
    public var isScanningLargeMedia: Bool = false
    public var hasScannedLargeMedia: Bool = false
    /// Files scanned so far while Large Media builds its own tree (no Disk Map results to search).
    public var largeMediaScannedFiles: Int?
    public var largeMediaThresholdMB: Int = 50
    public var largeMediaVideosOnly: Bool = true
    public var largeMediaIncludeSystemFiles: Bool = false

    public var duplicateGroups: [DuplicateGroup] = [] {
        didSet {
            knownCopies.add(duplicateGroups)
            updateLastCopyWarning()
        }
    }
    /// Outlives `duplicateGroups`, which only has the latest scan.
    @ObservationIgnored private var knownCopies = KnownCopies()
    /// What was deleted since the latest duplicate scan started, which may have seen it before that.
    @ObservationIgnored private var deletedDuringDuplicateScan: Set<String> = []
    public var isScanningDuplicates: Bool = false
    public var hasScannedDuplicates: Bool = false
    public var duplicateMinSizeMB: Int = 1
    public var duplicateProgress: DuplicateScanProgress?
    public var duplicateScanRoot: URL = FileManager.default.homeDirectoryForCurrentUser
    private var duplicateScanTask: Task<Void, Never>?

    // MARK: - Applications Manager State
    public var installedApps: [InstalledApplication] = []
    public var isScanningApps: Bool = false
    public var hasScannedApps: Bool = false

    // MARK: - Collector Staging Tray State
    public var stagedItems: [CleanupItem] = [] {
        didSet { updateLastCopyWarning() }
    }
    /// Set when emptying the Collector would leave no copy of a file that Duplicate Files has found.
    public private(set) var lastCopyWarning: LastCopyWarning?
    public var isCollectorExpanded: Bool = false
    public var isExecutingCleanup: Bool = false
    public var lastCleanupResult: CleanupExecutionResult?
    /// Why the last cleanup couldn't remove a staged item, keyed by the item's id (its path).
    /// Shown on the item's row in the Collector until it is removed, retried or unstaged.
    public var cleanupFailureReasons: [String: String] = [:]
    public var alertMessage: String?

    // MARK: - Engines
    private let scanEngine = ConcurrentScanEngine()
    private let safetyGuard = SafetyGuard()
    private let executor = CleanupExecutor()
    private let permissionMonitor = PermissionMonitor()

    @ObservationIgnored private var volumeObservers: [NSObjectProtocol] = []

    public init() {
        refreshEnvironment()
        // Follow drives being connected, ejected or renamed.
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            volumeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.volumesDidChange() }
            })
        }
    }

    private func volumesDidChange() {
        volumes = ConcurrentScanEngine.mountedVolumes()
        if rootNode != nil {
            mountLocations = Self.mountLocations(inside: scanTargetURL)
        }
    }

    /// Network shares and other volumes inside `target` that its scan can reach. A full disk scan
    /// skips `/Volumes`, so the other drives there aren't listed; they're scanned on their own.
    private static func mountLocations(inside target: URL) -> [MountLocation] {
        let locations = MountTable.current().browsableMounts(inside: target.path)
        guard target.path == "/" else { return locations }
        return locations.filter { !ConcurrentScanEngine.isSkippedByFullDiskScan($0.path) }
    }

    public func refreshEnvironment() {
        volumes = ConcurrentScanEngine.mountedVolumes()
        hasFullDiskAccess = permissionMonitor.hasFullDiskAccess()
    }

    // MARK: - Aggregated Telemetry

    public var totalOrphanBytes: UInt64 { orphanGroups.reduce(0) { $0 &+ $1.totalSize } }
    /// Leaves out the Unknown groups, which may belong to something that is still in use.
    public var likelyOrphanBytes: UInt64 {
        orphanGroups.reduce(0) { $0 &+ ($1.status == .likelyOrphaned ? $1.totalSize : 0) }
    }
    public var totalDevCacheBytes: UInt64 { devCacheItems.reduce(0) { $0 &+ $1.size } }
    public var totalDumpJunkBytes: UInt64 { dumpJunkItems.reduce(0) { $0 &+ $1.size } }
    public var totalLargeMediaBytes: UInt64 { largeMediaItems.reduce(0) { $0 &+ $1.size } }
    public var totalDuplicateWastedBytes: UInt64 { duplicateGroups.reduce(0) { $0 &+ $1.wastedSize } }
    public var totalStagedBytes: UInt64 { HomeDotfolder.totalBytes(of: stagedItems) }

    /// What a button that takes several items at once may stage out of `items`. Nothing while the
    /// orphan scan runs, because it may be about to call some of them Unknown.
    public func bulkSelectable(_ items: [CleanupItem]) -> [CleanupItem] {
        isScanningOrphans ? [] : OrphanAppGroup.excludingUnknown(items, in: orphanGroups)
    }

    public var totalReclaimableSmartBytes: UInt64 {
        likelyOrphanBytes &+ totalDuplicateWastedBytes &+
            OrphanAppGroup.excludingUnknown(devCacheItems + dumpJunkItems, in: orphanGroups).reduce(0) { $0 &+ $1.size }
    }

    public func sidebarBadgeBytes(for section: SidebarSection) -> UInt64 {
        switch section {
        case .overview, .diskMap, .applications: return 0
        case .orphanedAppData: return totalOrphanBytes
        case .devAndAppCaches: return totalDevCacheBytes
        case .dumpAndJunk: return totalDumpJunkBytes
        case .largeMedia: return totalLargeMediaBytes
        case .duplicates: return totalDuplicateWastedBytes
        }
    }

    // MARK: - Disk Scanner Controls

    public func startDiskScan(url: URL? = nil, navigateToMap: Bool = true) {
        let target = (url ?? scanTargetURL).standardizedFileURL
        scanTargetURL = target
        diskScanTask?.cancel()
        scanErrorMessage = nil
        isScanningDisk = true
        hoveredNodeID = nil
        selectedNodeID = nil
        skippedMounts = []
        scanningMountPath = nil
        zoomHistory = []
        attemptedFollowUpScans = []
        cloudFolders = Self.cloudFolders(inside: target)
        mountLocations = Self.mountLocations(inside: target)

        if navigateToMap {
            selectedSection = .diskMap
        }

        let engine = scanEngine
        let options = currentScanOptions
        let selection = LocationSelection(includedLocations)
        liveSelection = selection
        scanGeneration += 1
        let generation = scanGeneration
        diskScanTask = Task {
            do {
                for try await progress in engine.scan(url: target, options: options, selection: selection) {
                    guard self.scanGeneration == generation else { return }
                    self.scanProgress = progress
                    self.skippedMounts = progress.skippedMounts
                    if let node = progress.rootNode {
                        // Each tick brings a fresh shallow snapshot of the top level, so the map stays on
                        // the live root while scanning (zooming in is disabled until the scan finishes).
                        self.rootNode = node
                        self.currentZoomNode = node
                        self.unstageUnreadable(in: node)
                    }
                    if progress.isComplete {
                        self.isScanningDisk = false
                        self.showScanClickHint = false
                    }
                }
                guard self.scanGeneration == generation else { return }
                self.isScanningDisk = false
                self.refreshEnvironment()
                self.scanLocationsSwitchedOnLate()
            } catch {
                // A newer scan (or Stop) has taken over the scanning state; leave it alone.
                guard self.scanGeneration == generation else { return }
                self.isScanningDisk = false
                if !(error is CancellationError) {
                    self.scanErrorMessage = error.localizedDescription
                }
            }
        }
    }

    public func cancelDiskScan() {
        scanGeneration += 1
        diskScanTask?.cancel()
        diskScanTask = nil
        isScanningDisk = false
        scanningMountPath = nil
        liveSelection = nil
    }

    /// After a scan, scans in any location switched on while it ran that it had already passed, one
    /// at a time.
    private func scanLocationsSwitchedOnLate() {
        guard !isScanningDisk else { return }
        let pending = skippedMounts.first { mount in
            includedLocations.contains(mount.path)
                && !attemptedFollowUpScans.contains(mount.path)
                && node(forPath: mount.path)?.unscannedMount != nil
        }
        guard let pending, let node = node(forPath: pending.path) else { return }
        attemptedFollowUpScans.insert(pending.path)
        scanInPlace(node, opensResult: false)
    }

    /// The current user's cloud storage folders, when `target` contains them.
    private static func cloudFolders(inside target: URL) -> [CloudStorageFolder] {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let targetPath = target.path == "/" ? "/" : target.path + "/"
        guard (home.path + "/").hasPrefix(targetPath) || home.path == target.path else { return [] }
        return MountBoundary.cloudStorageFolders(home: home)
    }

    /// The node for a cloud storage folder or mount point in the current results, scanned or not.
    public func node(forPath path: String) -> FileNode? {
        _ = treeRevision
        return rootNode?.descendant(atPath: path)
    }

    /// True when a Settings switch already includes every location of this kind, so its own switch
    /// has no effect.
    public func isIncludedBySettings(_ kind: MountKind) -> Bool {
        switch kind {
        case .network, .fuse, .cloudStorage: return includeNetworkMounts
        case .localVolume: return false
        }
    }

    /// Includes or excludes a cloud storage folder or mount point in every future scan. Including one
    /// the current results haven't scanned scans it now, into those results. Excluding the one being
    /// scanned stops that scan, as the Stop button would. During a scan the change applies to it:
    /// a location it hasn't reached yet is scanned or left out, one switched off is dropped from its
    /// results, and one switched on that it already passed is scanned straight after it.
    public func setLocation(path: String, included: Bool) {
        if included {
            includedLocations.insert(path)
            attemptedFollowUpScans.remove(path)
            liveSelection?.paths = includedLocations
            if !isScanningDisk, let node = node(forPath: path), node.unscannedMount != nil {
                scanInPlace(node, opensResult: true)
            }
        } else {
            includedLocations.remove(path)
            liveSelection?.paths = includedLocations
            if scanningMountPath == path {
                cancelDiskScan()
                scanLocationsSwitchedOnLate()
            }
        }
    }

    /// Scans the folder the map is showing again, keeping the rest of the results. At the scan's
    /// root it is a fresh scan.
    public func rescanCurrentFolder() {
        guard !isScanningDisk, let node = currentZoomNode ?? rootNode else { return }
        if node.parent == nil {
            rescanAll()
        } else {
            scanInPlace(node, opensResult: false)
        }
    }

    /// Runs the last disk scan again from its root.
    public func rescanAll() {
        guard rootNode != nil else { return }
        startDiskScan(url: scanTargetURL, navigateToMap: false)
    }

    /// Scans one folder and slots the result into the existing tree in place of `placeholder`, so the
    /// breadcrumbs back to the scan's root keep working. Used for folders the last scan skipped (a
    /// mount point or cloud storage folder) and to rescan a folder. With `opensResult` the map moves
    /// to the scanned folder as a step Back can undo; otherwise it stays where it is.
    public func scanInPlace(_ placeholder: FileNode, opensResult: Bool) {
        guard !isScanningDisk else { return }
        guard let parent = placeholder.parent else {
            startDiskScan(url: placeholder.url, navigateToMap: false)
            return
        }
        let target = placeholder.url.standardizedFileURL
        diskScanTask?.cancel()
        scanErrorMessage = nil
        isScanningDisk = true
        scanningMountPath = target.path
        hoveredNodeID = nil
        selectedNodeID = placeholder.id

        let engine = scanEngine
        let options = currentScanOptions
        let selection = LocationSelection(includedLocations)
        liveSelection = selection
        scanGeneration += 1
        let generation = scanGeneration
        diskScanTask = Task {
            defer {
                // Unless a newer scan or Stop has already taken over the scanning state.
                if self.scanGeneration == generation {
                    self.isScanningDisk = false
                    self.scanningMountPath = nil
                    self.scanLocationsSwitchedOnLate()
                }
            }
            do {
                var finished: ScanProgress?
                for try await progress in engine.scan(url: target, options: options, selection: selection) {
                    guard self.scanGeneration == generation else { return }
                    self.scanProgress = progress
                    if progress.isComplete {
                        finished = progress
                    }
                }
                guard self.scanGeneration == generation,
                      let finished, let scanned = finished.rootNode,
                      parent.replaceChild(placeholder, with: scanned) else { return }
                // Replace what the old copy of this folder reported as skipped.
                self.skippedMounts.removeAll { $0.path == target.path || $0.path.hasPrefix(target.path + "/") }
                self.skippedMounts.append(contentsOf: finished.skippedMounts)
                self.treeRevision += 1
                self.unstageUnreadable(in: scanned)
                if opensResult {
                    // Opening the scanned folder is a step forward: Back returns to where it was clicked.
                    self.navigate(to: scanned)
                } else {
                    // A rescan: wherever the map was inside the old folder, show the new copy of it.
                    if let current = self.currentZoomNode {
                        let path = current.url.standardizedFileURL.path
                        self.currentZoomNode = scanned.descendant(atPath: path)
                            ?? (self.isInCurrentTree(current) ? current : scanned)
                    }
                    self.selectedNodeID = nil
                }
                self.pruneZoomHistory()
            } catch is CancellationError {
                // The placeholder stays in place.
            } catch {
                self.scanErrorMessage = error.localizedDescription
            }
        }
    }

    public func pickCustomFolderAndScan() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan Folder"
        panel.message = "Choose a folder or drive to map in GoClean"
        if panel.runModal() == .OK, let url = panel.url {
            startDiskScan(url: url, navigateToMap: true)
        }
    }

    /// Re-runs the last disk scan with network and FUSE/cloud mounts included.
    public func rescanIncludingNetworkMounts() {
        includeNetworkMounts = true
        startDiskScan(url: scanTargetURL, navigateToMap: false)
    }

    public func zoomTo(node: FileNode) {
        guard node.isDirectory else {
            selectedNodeID = node.id
            return
        }
        // An unscanned mount point or cloud folder opens by scanning it into the current results.
        if node.unscannedMount != nil, !isScanningDisk {
            scanInPlace(node, opensResult: true)
            return
        }
        // Mid-scan nodes are shallow snapshots without children; the next progress tick would undo
        // the zoom anyway. Folders open once the scan has finished.
        guard !isScanningDisk else {
            selectedNodeID = node.id
            flashScanClickHint()
            return
        }
        navigate(to: node)
    }

    private func flashScanClickHint() {
        showScanClickHint = true
        scanClickHintGeneration += 1
        let generation = scanClickHintGeneration
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if self.scanClickHintGeneration == generation {
                self.showScanClickHint = false
            }
        }
    }

    /// Moves the map to `node`, remembering where it was so `zoomOut()` can return there.
    private func navigate(to node: FileNode) {
        if let current = currentZoomNode, current !== node {
            zoomHistory.append(current)
            if zoomHistory.count > Self.maxZoomHistory {
                zoomHistory.removeFirst(zoomHistory.count - Self.maxZoomHistory)
            }
        }
        currentZoomNode = node
        hoveredNodeID = nil
        selectedNodeID = nil
    }

    /// The folder `zoomOut()` will show: the last one visited, or with no history the current
    /// folder's parent. The history is pruned whenever the tree changes, so this stays cheap enough
    /// to read while rendering.
    public var zoomOutTarget: FileNode? {
        zoomHistory.last ?? currentZoomNode?.parent
    }

    /// True when `zoomOut()` returns to a visited folder rather than the parent folder.
    public var zoomOutGoesBack: Bool {
        !zoomHistory.isEmpty
    }

    /// Drops visited folders that are no longer in the results (deleted, or a placeholder that a
    /// scan replaced) and repeats left behind by that.
    private func pruneZoomHistory() {
        var kept: [FileNode] = []
        for node in zoomHistory where isInCurrentTree(node) && kept.last !== node {
            kept.append(node)
        }
        while kept.last === currentZoomNode, !kept.isEmpty { kept.removeLast() }
        zoomHistory = kept
    }

    /// Goes back to the previously visited folder, like a browser's Back button. With no history
    /// (straight after a scan) it goes up to the parent folder instead.
    public func zoomOut() {
        while let previous = zoomHistory.popLast() {
            if isInCurrentTree(previous), previous !== currentZoomNode {
                currentZoomNode = previous
                hoveredNodeID = nil
                selectedNodeID = nil
                return
            }
        }
        if let parent = currentZoomNode?.parent {
            currentZoomNode = parent
            hoveredNodeID = nil
            selectedNodeID = nil
        }
    }

    /// Whether `node` is still part of the scan results (deleted items and replaced placeholders
    /// are not).
    private func isInCurrentTree(_ node: FileNode) -> Bool {
        guard let root = rootNode else { return false }
        var cursor: FileNode? = node
        while let current = cursor {
            if current === root { return true }
            guard let parent = current.parent,
                  parent.children.contains(where: { $0 === current }) else { return false }
            cursor = parent
        }
        return false
    }

    // MARK: - Smart Buckets Orchestration

    public func runSmartScanAll() {
        Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.scanOrphans() }
                group.addTask { await self.scanDevCaches() }
                group.addTask { await self.scanDumpAndJunk() }
                group.addTask { await self.scanLargeMedia() }
                group.addTask { await self.scanApplications() }
            }
        }
    }

    public func scanOrphans() async {
        guard !isScanningOrphans else { return }
        isScanningOrphans = true
        let analyzer = OrphanAppAnalyzer()
        let results = await analyzer.analyze()
        orphanGroups = results
        hasScannedOrphans = true
        isScanningOrphans = false
    }

    public func scanDevCaches() async {
        guard !isScanningDevCaches else { return }
        isScanningDevCaches = true
        let analyzer = DevCacheAnalyzer()
        async let dotfolders = HomeDotfolderAnalyzer().analyze()
        let results = await analyzer.analyze(existingTree: rootNode)
        homeDotfolders = await dotfolders
        devCacheItems = HomeDotfolder.removingDotfolders(from: results)
        unstageIneligibleDotfolders()
        hasScannedDevCaches = true
        isScanningDevCaches = false
    }

    public func scanDumpAndJunk() async {
        guard !isScanningDumps else { return }
        isScanningDumps = true
        let analyzer = DumpAndJunkAnalyzer()
        let results = await analyzer.analyze(existingTree: rootNode)
        dumpJunkItems = results
        hasScannedDumps = true
        isScanningDumps = false
    }

    public func scanLargeMedia() async {
        guard !isScanningLargeMedia else { return }
        isScanningLargeMedia = true
        let thresholdBytes = UInt64(max(1, largeMediaThresholdMB)) * 1024 * 1024
        let analyzer = LargeMediaAnalyzer(rootDirectory: scanTargetURL)
        let results = await analyzer.analyze(
            existingTree: rootNode,
            minimumBytes: thresholdBytes,
            videosOnly: largeMediaVideosOnly,
            includeSystemFiles: largeMediaIncludeSystemFiles,
            scanOptions: currentScanOptions,
            progress: { [weak self] files in
                Task { @MainActor in
                    guard let self, self.isScanningLargeMedia else { return }
                    self.largeMediaScannedFiles = files
                }
            }
        )
        largeMediaScannedFiles = nil
        largeMediaItems = results
        hasScannedLargeMedia = true
        isScanningLargeMedia = false
    }

    public func scanDuplicates(root: URL? = nil) {
        let target = (root ?? duplicateScanRoot).standardizedFileURL
        duplicateScanRoot = target
        duplicateScanTask?.cancel()
        deletedDuringDuplicateScan = []
        isScanningDuplicates = true
        duplicateProgress = DuplicateScanProgress(
            stage: "Starting duplicate scan…",
            filesInspected: 0,
            candidateGroups: 0,
            verifiedGroups: 0
        )

        let minBytes = UInt64(max(1, duplicateMinSizeMB)) * 1024 * 1024
        let finder = DuplicateFinder()
        duplicateScanTask = Task {
            do {
                let groups = try await finder.findDuplicates(
                    in: target,
                    minimumBytes: minBytes,
                    onProgress: { progress in
                        Task { @MainActor in
                            self.duplicateProgress = progress
                        }
                    }
                )
                try await self.publishDuplicates(groups)
                self.hasScannedDuplicates = true
                self.isScanningDuplicates = false
            } catch is CancellationError {
                self.isScanningDuplicates = false
            } catch {
                self.isScanningDuplicates = false
                self.alertMessage = "Duplicate scan failed: \(error.localizedDescription)"
            }
        }
    }

    /// Shows what a scan found, without the copies that have been deleted or changed since it saw them.
    func publishDuplicates(_ groups: [DuplicateGroup]) async throws {
        let known = {
            var copies = knownCopies
            copies.add(groups)
            return copies
        }()
        let gone = await Task.detached { known.missingOrChanged() }.value
        try Task.checkCancellation()

        // Read again: the Collector may have been emptied while the disk was checked.
        let deleted = deletedDuringDuplicateScan
        knownCopies.add(groups)
        knownCopies.forget(where: deleted.covers)
        knownCopies.setGone(gone)
        duplicateGroups = groups.compactMap { group in
            group.removing { gone.contains($0) || deleted.covers($0) }
        }
    }

    public func cancelDuplicateScan() {
        duplicateScanTask?.cancel()
        duplicateScanTask = nil
        isScanningDuplicates = false
    }

    public func smartStageDuplicates(strategy: DuplicateSelectionStrategy) {
        // Choose among the copies that aren't collected yet, so that one of those is always kept.
        let collected = stagedPaths
        let groups = duplicateGroups.compactMap { $0.removing(where: collected.covers) }
        let selected = DuplicateFinder.selectDuplicates(in: groups, strategy: strategy)
        stageItems(selected)
    }

    public func scanApplications() async {
        guard !isScanningApps else { return }
        isScanningApps = true
        let engine = ApplicationDiscoveryEngine()
        let apps = await engine.discoverAll()
        installedApps = apps
        hasScannedApps = true
        isScanningApps = false
    }

    // MARK: - Collector Staging Tray

    public var stagedPaths: Set<String> { Set(stagedItems.map(\.id)) }

    private func updateLastCopyWarning() {
        let warning = LastCopyWarning(copies: knownCopies, collectedPaths: stagedPaths)
        if warning != lastCopyWarning { lastCopyWarning = warning }
    }

    public func isStaged(url: URL) -> Bool {
        let key = url.standardizedFileURL.path
        return stagedItems.contains { $0.id == key }
    }

    public func toggleStage(item: CleanupItem) {
        if isStaged(url: item.url) {
            unstage(id: item.id)
        } else {
            stageItems([item])
        }
    }

    public func stageNode(_ node: FileNode) {
        // Its contents were never scanned, so its size is unknown: never stage a whole mount for deletion.
        guard node.unscannedMount == nil else {
            alertMessage = "\(node.name) is a mount point that wasn't scanned, so it can't be staged. Scan it on its own first."
            return
        }
        guard !node.isAwaitingScan else {
            alertMessage = "The scan hasn't opened \(node.name) yet, so it can't be staged. Let the scan finish, or scan the folder on its own."
            return
        }
        guard node.canBeStaged else {
            alertMessage = "GoClean isn't allowed to read \(node.name), so it can't tell what is inside or how big it is, and it can't be staged."
            return
        }
        let classifier = FileSafetyClassifier()
        let evaluated = classifier.classify(
            url: node.url,
            defaultConfidence: .review,
            defaultRationale: "Selected from Disk Map"
        )
        let item = CleanupItem(
            url: node.url,
            displayName: node.name,
            subtitle: node.url.deletingLastPathComponent().path,
            size: max(node.physicalSize, node.logicalSize),
            bucket: .diskMap,
            confidence: evaluated.confidence,
            rationale: evaluated.rationale,
            lastModified: node.modificationDate,
            tag: node.dominantCategory.rawValue,
            isDirectory: node.isDirectory
        )
        stageItems([item])
    }

    public func stageItems(_ items: [CleanupItem]) {
        var staged = stagedItems
        var existingIDs = stagedPaths
        var blockedReasons: [String] = []

        for item in items {
            if existingIDs.contains(item.id) { continue }
            switch safetyGuard.validate(url: item.url) {
            case .allowed:
                staged.append(item)
                existingIDs.insert(item.id)
            case .blocked(let reason):
                blockedReasons.append(reason)
            }
        }

        stagedItems = staged.sorted { $0.size > $1.size }

        if let firstBlock = blockedReasons.first {
            alertMessage = "Protected path skipped: \(firstBlock)"
        }
    }

    /// Takes folders out of the Collector that a scan has now found it can't read: what they hold
    /// is no longer known, so they can't stay queued for deletion.
    private func unstageUnreadable(in tree: FileNode) {
        guard !stagedItems.isEmpty else { return }
        let paths = tree.unreadablePaths(among: stagedItems.map(\.id))
        guard let first = paths.first else { return }
        paths.forEach(unstage(id:))
        let name = (first as NSString).lastPathComponent
        let what = paths.count == 1 ? "\(name) was" : "\(name) and \(paths.count - 1) more were"
        alertMessage = "\(what) taken out of the Collector: GoClean is no longer allowed to read what is inside."
    }

    /// Takes home folders out of the Collector when the latest scan says they can't be collected:
    /// their app is back, or a protected folder now links into them.
    private func unstageIneligibleDotfolders() {
        let items = HomeDotfolder.noLongerStageable(among: stagedItems, current: homeDotfolders)
        guard let first = items.first else { return }
        items.forEach { unstage(id: $0.id) }
        let what = items.count == 1 ? "\(first.displayName) was" : "\(first.displayName) and \(items.count - 1) more were"
        alertMessage = "\(what) taken out of the Collector: the latest scan no longer shows that the app is gone."
    }

    public func unstage(id: String) {
        stagedItems.removeAll { $0.id == id }
        cleanupFailureReasons[id] = nil
    }

    public func clearCollector() {
        stagedItems.removeAll()
        cleanupFailureReasons.removeAll()
        isCollectorExpanded = false
    }

    public func executeCollector(mode: DeletionMode) async {
        guard !stagedItems.isEmpty, !isExecutingCleanup else { return }
        isExecutingCleanup = true
        let batch = stagedItems
        let result = await executor.execute(items: batch, mode: mode)

        let succeededSet = Set(result.succeededURLs.map { $0.standardizedFileURL.path })
        stagedItems.removeAll { succeededSet.contains($0.id) }
        pruneDeletedPaths(succeededSet)

        cleanupFailureReasons = Dictionary(
            result.failures.map { ($0.url.standardizedFileURL.path, $0.reason) },
            uniquingKeysWith: { first, _ in first }
        )
        lastCleanupResult = result
        isExecutingCleanup = false
        if stagedItems.isEmpty {
            isCollectorExpanded = false
        } else if !result.failures.isEmpty {
            // Open the queue so the items that are still there show why.
            isCollectorExpanded = true
        }
        refreshEnvironment()
    }

    public func uninstallApplication(
        _ app: InstalledApplication,
        includeAssociatedFiles: Bool,
        mode: DeletionMode = .moveToTrash
    ) async -> CleanupExecutionResult {
        isExecutingCleanup = true
        let result = await executor.uninstall(
            application: app,
            includeAssociatedFiles: includeAssociatedFiles,
            mode: mode
        )

        let succeededSet = Set(result.succeededURLs.map { $0.standardizedFileURL.path })
        if succeededSet.contains(app.installPath.standardizedFileURL.path) {
            installedApps.removeAll { $0.id == app.id }
        }
        pruneDeletedPaths(succeededSet)
        lastCleanupResult = result
        isExecutingCleanup = false
        refreshEnvironment()
        return result
    }

    private func pruneDeletedPaths(_ deletedPaths: Set<String>) {
        guard !deletedPaths.isEmpty else { return }

        // Prune disk tree
        if let rootNode {
            for path in deletedPaths {
                rootNode.removeNode(at: URL(fileURLWithPath: path))
            }
        }
        pruneZoomHistory()

        // Prune bucket results, and what was inside a deleted folder with it
        let wasDeleted = deletedPaths.covers
        orphanGroups = orphanGroups.compactMap { group in
            let remaining = group.items.filter { !wasDeleted($0.id) }
            guard !remaining.isEmpty else { return nil }
            return OrphanAppGroup(
                id: group.id,
                appName: group.appName,
                bundleHint: group.bundleHint,
                status: group.status,
                rationale: group.rationale,
                items: remaining
            )
        }
        devCacheItems.removeAll { wasDeleted($0.id) }
        homeDotfolders.removeAll { wasDeleted($0.id) }
        dumpJunkItems.removeAll { wasDeleted($0.id) }
        largeMediaItems.removeAll { wasDeleted($0.id) }
        knownCopies.forget(where: wasDeleted)
        deletedDuringDuplicateScan.formUnion(deletedPaths)
        // Smart Select must never keep a copy that is gone and collect the last one that isn't.
        duplicateGroups = duplicateGroups.compactMap { $0.removing(where: wasDeleted) }
    }

    public func openFullDiskAccessSettings() {
        // Trigger a fresh TCC probe first, then open System Settings -> Full Disk Access
        _ = permissionMonitor.hasFullDiskAccess()
        NSWorkspace.shared.open(PermissionMonitor.fullDiskAccessSettingsURL)
    }

    /// Reveals the running GoClean.app bundle in Finder so the user can drag it into
    /// System Settings -> Privacy & Security -> Full Disk Access (or select it via '+').
    public func revealAppInFinder() {
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension.lowercased() == "app" {
            NSWorkspace.shared.activateFileViewerSelecting([bundleURL])
        } else {
            // Fallback when launched directly via `swift run`
            let fallbackApp = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("build/GoClean.app")
            if FileManager.default.fileExists(atPath: fallbackApp.path) {
                NSWorkspace.shared.activateFileViewerSelecting([fallbackApp])
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([bundleURL])
            }
        }
    }
}
