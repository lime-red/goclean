import GoCleanCore
import SwiftUI

/// Container for the Disk Map feature combining breadcrumbs, view mode switcher
/// (Orbital Map / Treemap / Tree List), live scan progress bar, and bidirectional file inspector.
public struct DiskMapContainerView: View {
    @Bindable public var viewModel: AppViewModel
    /// The folder whose file list was expanded past the first `listRowLimit` rows.
    @State private var fullListNodeID: UUID?
    private static let listRowLimit = 250

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 0) {
            DiskMapTopBar(viewModel: viewModel)
            Divider()

            if viewModel.isScanningDisk {
                ScanStatusStrip(viewModel: viewModel)
                Divider()
            }

            if !viewModel.isScanningDisk, !viewModel.skippedMounts.isEmpty, viewModel.rootNode != nil {
                skippedMountsBanner
                Divider()
            }

            if let zoomNode = viewModel.currentZoomNode ?? viewModel.rootNode {
                mainWorkspace(zoomNode: zoomNode)
                    // A split view that touches the sidebar extends underneath it, and then adds the
                    // sidebar's width to the map's minimum, which pushes the window's content out of
                    // both its sides. Not touching it is enough.
                    .padding(.leading, WindowLayout.mapLeadingInset)
                    .overlay(alignment: .top) {
                        if viewModel.showScanClickHint {
                            Label("Folders open when the scan finishes", systemImage: "hourglass")
                                .font(.callout.weight(.medium))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(.regularMaterial, in: Capsule())
                                .shadow(radius: 6, y: 2)
                                .padding(.top, 14)
                                .transition(.move(edge: .top).combined(with: .opacity))
                                .allowsHitTesting(false)
                        }
                    }
                    .animation(.easeOut(duration: 0.2), value: viewModel.showScanClickHint)
            } else {
                EmptyBucketStateView(
                    systemImage: "circle.hexagongrid.circle.fill",
                    title: "Ready to Map Your Storage",
                    description: "Launch a high-speed APFS-aware scan of your Home folder, \(ConcurrentScanEngine.startupDiskName), or any folder to explore disk usage in the Luminous Orbital Map.",
                    actionTitle: "Scan Home Folder",
                    accentColor: GoCleanTheme.accentIndigo,
                    isLoading: viewModel.isScanningDisk
                ) {
                    viewModel.startDiskScan(url: FileManager.default.homeDirectoryForCurrentUser)
                }
            }
        }
    }

    // MARK: - Skipped Mounts

    private var skippedMountsBanner: some View {
        let mounts = viewModel.skippedMounts
        let names = mounts.prefix(3).map { $0.url.lastPathComponent }.joined(separator: ", ")
        let more = mounts.count > 3 ? " and \(mounts.count - 3) more" : ""
        let hasRemote = mounts.contains { $0.kind != .localVolume }
        let atRoot = viewModel.currentZoomNode == nil || viewModel.currentZoomNode === viewModel.rootNode
        return HStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.xmark")
                .foregroundStyle(GoCleanTheme.accentSky)
            VStack(alignment: .leading, spacing: 2) {
                Text(mounts.count == 1 ? "1 folder was not scanned" : "\(mounts.count) folders were not scanned")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text("\(names)\(more). Click one in the list to scan it into these results.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if !atRoot && (!viewModel.cloudFolders.isEmpty || !viewModel.mountLocations.isEmpty),
               let root = viewModel.rootNode {
                Button("Show Locations") {
                    viewModel.zoomTo(node: root)
                }
                .fixedSize()
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if hasRemote && !viewModel.includeNetworkMounts {
                Button("Rescan Including Network & Cloud Mounts") {
                    viewModel.rescanIncludingNetworkMounts()
                }
                .fixedSize()
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(GoCleanTheme.accentSky.opacity(0.08))
    }

    // MARK: - Split Workspace

    @ViewBuilder
    private func mainWorkspace(zoomNode: FileNode) -> some View {
        switch viewModel.diskMapMode {
        case .orbital:
            HSplitView {
                OrbitalMapView(
                    rootNode: zoomNode,
                    hoveredNodeID: $viewModel.hoveredNodeID,
                    selectedNodeID: $viewModel.selectedNodeID,
                    canZoomOut: viewModel.zoomOutTarget != nil,
                    onZoomIn: { viewModel.zoomTo(node: $0) },
                    onZoomOut: { viewModel.zoomOut() },
                    onStageNode: { viewModel.stageNode($0) }
                )
                .help(viewModel.isScanningDisk ? "Folders open when the scan finishes" : "")
                .modifier(UnreadableFolders(zoomNode: zoomNode))
                .frame(minWidth: WindowLayout.mapMinWidth, maxWidth: .infinity, maxHeight: .infinity)
                .padding(WindowLayout.mapPadding)

                inspectorList(for: zoomNode)
                    .frame(minWidth: WindowLayout.inspectorMinWidth, idealWidth: 380, maxWidth: 480)
            }

        case .treemap:
            HSplitView {
                TreemapView(
                    rootNode: zoomNode,
                    hoveredNodeID: $viewModel.hoveredNodeID,
                    selectedNodeID: $viewModel.selectedNodeID,
                    onZoomIn: { viewModel.zoomTo(node: $0) },
                    onStageNode: { viewModel.stageNode($0) }
                )
                .help(viewModel.isScanningDisk ? "Folders open when the scan finishes" : "")
                .modifier(UnreadableFolders(zoomNode: zoomNode))
                .frame(minWidth: WindowLayout.mapMinWidth, maxWidth: .infinity, maxHeight: .infinity)
                .padding(WindowLayout.mapPadding)

                inspectorList(for: zoomNode)
                    .frame(minWidth: WindowLayout.inspectorMinWidth, idealWidth: 380, maxWidth: 480)
            }

        case .list:
            inspectorList(for: zoomNode)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Bidirectional File Inspector List

    private func inspectorList(for zoomNode: FileNode) -> some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(zoomNode.name)
                        .font(.headline)
                        .lineLimit(1)
                    if zoomNode.isUnreadable {
                        Label("No access", systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(zoomNode.children.count.formatted()) entries • \(ByteFormatting.string(from: zoomNode.physicalSize)) on this Mac")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if let note = zoomNode.unreadableNote {
                        Label(note, systemImage: "lock.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help("Their contents aren't counted in the size of this folder.")
                    }
                    let tally = zoomNode.cloudTally
                    if tally.cloudOnlyFiles > 0, tally.unscannedFolders > 0 {
                        // Some folders inside weren't scanned, so "all" or "x of y" can't be claimed.
                        Label("\(tally.cloudOnlyFiles.formatted()) cloud-only \(tally.cloudOnlyFiles == 1 ? "file" : "files") in what was scanned • \(ByteFormatting.string(from: tally.cloudOnlyBytes)) online",
                              systemImage: "cloud")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(GoCleanTheme.accentSky)
                            .help("Cloud-only files take no space on this Mac. Some folders inside weren't scanned, so there may be more.")
                    } else if tally.cloudOnlyFiles > 0 {
                        let online = ByteFormatting.string(from: tally.cloudOnlyBytes)
                        let total = tally.cloudOnlyFiles + tally.downloadedFiles
                        Label(tally.downloadedFiles == 0
                              ? "All \(tally.cloudOnlyFiles.formatted()) \(tally.cloudOnlyFiles == 1 ? "file is" : "files are") cloud only • \(online) online"
                              : "Partly downloaded: \(tally.downloadedFiles.formatted()) of \(total.formatted()) files on this Mac • \(online) more online",
                              systemImage: tally.downloadedFiles == 0 ? "cloud" : "icloud.and.arrow.down")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(GoCleanTheme.accentSky)
                            .help("Counts every file in this folder and the folders inside it, apart from Finder's own .DS_Store files. Cloud-only files take no space on this Mac, so they're listed after the downloaded files and left out of the map, which shows space used on disk.")
                    }
                }
                Spacer()
                if zoomNode.unscannedMount == nil {
                    Button {
                        viewModel.rescanCurrentFolder()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(viewModel.isScanningDisk)
                    .help(zoomNode.parent == nil ? "Rescan \(zoomNode.name)" : "Rescan \(zoomNode.name), keeping the rest of the results")
                }
                if let target = viewModel.zoomOutTarget {
                    let goesBack = viewModel.zoomOutGoesBack
                    Button {
                        viewModel.zoomOut()
                    } label: {
                        Label(goesBack ? "Back" : "Up",
                              systemImage: goesBack ? "chevron.backward" : "arrow.up.left")
                            .fixedSize()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(goesBack ? "Back to \(target.name)" : "Up to \(target.name)")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.primary.opacity(0.03))

            Divider()

            ScrollView {
                LazyVStack(spacing: 4) {
                    let _ = viewModel.treeRevision
                    if zoomNode.parent == nil {
                        if !viewModel.cloudFolders.isEmpty {
                            LocationsSection(
                                viewModel: viewModel,
                                title: "Cloud Storage",
                                systemImage: "cloud",
                                expandedKey: "GoClean.cloudSectionExpanded",
                                items: viewModel.cloudFolders.map(ScanLocationItem.init(cloudFolder:))
                            )
                            .padding(.bottom, 6)
                        }
                        if !viewModel.mountLocations.isEmpty {
                            LocationsSection(
                                viewModel: viewModel,
                                title: viewModel.mountLocations.allSatisfy { $0.kind == .network } ? "Network" : "Network & Volumes",
                                systemImage: "network",
                                expandedKey: "GoClean.networkSectionExpanded",
                                items: viewModel.mountLocations.map(ScanLocationItem.init(mount:))
                            )
                            .padding(.bottom, 6)
                        }
                    }
                    let showsAll = fullListNodeID == zoomNode.id
                    let rowLimit = showsAll ? zoomNode.children.count : Self.listRowLimit
                    ForEach(Array(zoomNode.children.prefix(rowLimit).enumerated()), id: \.element.id) { idx, child in
                        FileInspectorRow(
                            node: child,
                            parentTotal: max(1, zoomNode.physicalSize),
                            accentColor: GoCleanTheme.orbitalColor(for: child, ringDepth: 0, siblingIndex: idx),
                            isHovered: viewModel.hoveredNodeID == child.id,
                            isStillScanning: viewModel.scanningMountPath.map { $0 == child.url.path }
                                ?? (viewModel.isScanningDisk
                                && child.isDirectory
                                && child.unscannedMount == nil
                                && !(viewModel.scanProgress?.completedTopLevelIDs.contains(child.id) ?? false)),
                            isStaged: viewModel.isStaged(url: child.url),
                            onSelect: {
                                if child.isDirectory {
                                    viewModel.zoomTo(node: child)
                                } else {
                                    QuickLookController.shared.preview(url: child.url)
                                }
                            },
                            onToggleStage: {
                                if viewModel.isStaged(url: child.url) {
                                    viewModel.unstage(id: child.url.standardizedFileURL.path)
                                } else {
                                    viewModel.stageNode(child)
                                }
                            }
                        )
                        .onHover { hovering in
                            if hovering {
                                viewModel.hoveredNodeID = child.id
                            } else if viewModel.hoveredNodeID == child.id {
                                viewModel.hoveredNodeID = nil
                            }
                        }
                    }
                    if zoomNode.children.count > rowLimit {
                        let hidden = zoomNode.children.dropFirst(rowLimit)
                        let hiddenCloudOnly = hidden.filter(\.isCloudPlaceholder).count
                        Button {
                            fullListNodeID = zoomNode.id
                        } label: {
                            VStack(spacing: 2) {
                                Text("Show \(hidden.count.formatted()) more")
                                    .font(.caption.weight(.semibold))
                                Text(hiddenCloudOnly > 0
                                     ? "Smaller items, including \(hiddenCloudOnly.formatted()) cloud-only files"
                                     : "The smaller items in this folder")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(.top, 4)
                    }
                }
                .padding(10)
            }
        }
    }
}

extension FileNode {
    /// "Includes 3 folders it couldn't read", or nil when the whole folder was read.
    fileprivate var unreadableNote: String? {
        guard unreadableFolderCount > 0 else { return nil }
        return unreadableFolderCount == 1
            ? "Includes 1 folder it couldn't read"
            : "Includes \(unreadableFolderCount.formatted()) folders it couldn't read"
    }
}

/// Shows on a map what it can't draw to scale: a strip naming the folders the scan couldn't read,
/// or a "No Access" notice in place of the map when the open folder is one of them.
private struct UnreadableFolders: ViewModifier {
    let zoomNode: FileNode
    private static let maxNamed = 3

    func body(content: Content) -> some View {
        if zoomNode.isUnreadable {
            ContentUnavailableView(
                "No Access",
                systemImage: "lock.fill",
                description: Text("GoClean isn't allowed to read \(zoomNode.name), so its size is unknown.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 8) {
                content
                let unreadable = zoomNode.children.filter(\.isUnreadable)
                if !unreadable.isEmpty {
                    strip(unreadable)
                }
            }
        }
    }

    private func strip(_ folders: [FileNode]) -> some View {
        let names = folders.prefix(Self.maxNamed).map(\.name).joined(separator: ", ")
        let more = folders.count > Self.maxNamed ? " and \((folders.count - Self.maxNamed).formatted()) more" : ""
        return HStack(spacing: 6) {
            Image(systemName: "lock.fill")
            Text("No access")
                .fontWeight(.semibold)
                .fixedSize()
            Text("\(names)\(more)")
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .help("GoClean isn't allowed to read these folders. Their size is unknown, so they aren't drawn or counted.")
    }
}

private struct FileInspectorRow: View {
    let node: FileNode
    let parentTotal: UInt64
    let accentColor: Color
    let isHovered: Bool
    let isStillScanning: Bool
    let isStaged: Bool
    let onSelect: () -> Void
    let onToggleStage: () -> Void

    private var iconName: String {
        switch node.unscannedMount {
        case .network: return "network"
        case .fuse, .cloudStorage: return "cloud"
        case .localVolume: return "externaldrive"
        case nil where node.isUnreadable: return "lock.fill"
        case nil: return node.isDirectory ? "folder.fill" : (node.isCloudPlaceholder ? "cloud" : "doc.fill")
        }
    }

    var body: some View {
        let fraction = min(1.0, Double(node.physicalSize) / Double(parentTotal))
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 14))
                .foregroundStyle(accentColor)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(node.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if isStillScanning {
                        ProgressView()
                            .controlSize(.mini)
                            .help("Still scanning this folder")
                    }

                    if node.isCloudPlaceholder || node.isEntirelyCloudOnly {
                        Text("Cloud only")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(GoCleanTheme.accentSky.opacity(0.16), in: Capsule())
                            .foregroundStyle(GoCleanTheme.accentSky)
                            .help(node.isDirectory
                                  ? "Nothing in this folder is downloaded: all \(node.cloudTally.cloudOnlyFiles.formatted()) files inside are stored in the cloud (worked out from its contents)"
                                  : "Not downloaded: stored in the cloud, it takes no space on this Mac")
                    }

                    if let mount = node.unscannedMount {
                        Text("\(mount.displayName) · not scanned")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(GoCleanTheme.accentSky.opacity(0.16), in: Capsule())
                            .foregroundStyle(GoCleanTheme.accentSky)
                            .help("Click to scan it into these results")
                    }
                }

                if let note = node.unreadableNote {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("Their contents aren't counted in the size of this folder.")
                }

                if !node.isUnreadable {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.06))
                            Capsule()
                                .fill(accentColor.opacity(0.75))
                                .frame(width: max(3, geo.size.width * fraction))
                        }
                    }
                    .frame(height: 4)
                }
            }

            Spacer(minLength: 4)

            if node.isUnreadable {
                Text("No access")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .help("GoClean isn't allowed to read this folder, so its size is unknown and isn't counted.")
            } else {
                Text(node.hasKnownSize ? ByteFormatting.string(from: node.physicalSize) : "—")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }

            HStack(spacing: 4) {
                Button {
                    QuickLookController.shared.preview(url: node.url)
                } label: {
                    Image(systemName: "eye")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Quick Look")

                Button {
                    QuickLookController.shared.revealInFinder(url: node.url)
                } label: {
                    Image(systemName: "folder")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Reveal in Finder")

                Button(action: onToggleStage) {
                    Image(systemName: isStaged ? "checkmark.circle.fill" : "plus.circle")
                        .font(.system(size: 15))
                        .foregroundStyle(isStaged ? GoCleanTheme.accentEmerald : accentColor)
                }
                .buttonStyle(.plain)
                .disabled(!isStaged && !node.canBeStaged) // a staged item can always be taken out
                .help(isStaged ? "Remove from Collector" : "Stage in Collector")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHovered ? accentColor.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}
