import GoCleanCore
import SwiftUI

/// Breadcrumbs, live scan counter and view-mode switcher above the Disk Map.
///
/// A separate view so that it only re-renders for state it reads. Hovering the map changes
/// `hoveredNodeID` many times a second; when this bar lived in the container's body, every hover
/// rebuilt the segmented control and made it twitch.
struct DiskMapTopBar: View {
    @Bindable var viewModel: AppViewModel

    var body: some View {
        HStack(spacing: 12) {
            if let zoomNode = viewModel.currentZoomNode ?? viewModel.rootNode {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        let chain = zoomNode.breadcrumbChain
                        ForEach(Array(chain.enumerated()), id: \.element.id) { idx, node in
                            if idx > 0 {
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Button {
                                viewModel.zoomTo(node: node)
                            } label: {
                                Text(node.name)
                                    .font(.caption.weight(idx == chain.count - 1 ? .bold : .medium))
                                    .foregroundStyle(idx == chain.count - 1 ? .primary : .secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(
                                        idx == chain.count - 1 ? Color.primary.opacity(0.08) : Color.clear,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                Text("Disk Map")
                    .font(.headline)
            }

            Spacer()

            if viewModel.isScanningDisk, let progress = viewModel.scanProgress {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("\(progress.scannedFiles.formatted()) files • \(ByteFormatting.string(from: progress.scannedBytes))")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(GoCleanTheme.accentTeal.opacity(0.12), in: Capsule())
            }

            DiskMapModePicker(viewModel: viewModel)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

/// The Orbital Map / Treemap / Tree List switcher, isolated so it only re-renders when the mode changes.
private struct DiskMapModePicker: View {
    @Bindable var viewModel: AppViewModel

    var body: some View {
        Picker("View Mode", selection: $viewModel.diskMapMode) {
            ForEach(DiskMapViewMode.allCases) { mode in
                Label(mode.rawValue, systemImage: mode.systemImage)
                    .tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 260)
        .fixedSize()
    }
}

/// Shown under the top bar while a disk scan runs: the folder being read, folders done, and elapsed time.
struct ScanStatusStrip: View {
    let viewModel: AppViewModel

    var body: some View {
        if let progress = viewModel.scanProgress {
            let topLevelFolders = (progress.rootNode?.children ?? []).filter { $0.isDirectory && $0.unscannedMount == nil }
            let done = topLevelFolders.filter { progress.completedTopLevelIDs.contains($0.id) }.count
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.gearshape")
                    .foregroundStyle(GoCleanTheme.accentTeal)
                Text(progress.currentPath.isEmpty
                     ? "Starting…"
                     : (progress.currentPath as NSString).abbreviatingWithTildeInPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(progress.currentPath)
                Spacer(minLength: 12)
                Group {
                    if !topLevelFolders.isEmpty {
                        Text("\(done) of \(topLevelFolders.count) folders done")
                    }
                    Text("\(progress.scannedDirectories.formatted()) folders read")
                    Text(Self.elapsed(progress.elapsedSeconds))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
            .background(GoCleanTheme.accentTeal.opacity(0.06))
        }
    }

    private static func elapsed(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
