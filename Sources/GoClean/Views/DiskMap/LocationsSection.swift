import AppKit
import GoCleanCore
import SwiftUI

/// A cloud storage folder or mount point listed at the top of the scan root's file list.
struct ScanLocationItem: Identifiable {
    let path: String
    let title: String
    let subtitle: String?
    let systemImage: String
    let kind: MountKind
    /// A cloud storage folder whose provider was uninstalled; only Finder can clean it up.
    var isOrphaned = false

    var id: String { path }
    var folderName: String { (path as NSString).lastPathComponent }

    init(cloudFolder folder: CloudStorageFolder) {
        path = folder.path
        kind = .cloudStorage
        switch folder.status {
        case .active:
            title = folder.providerName
            subtitle = folder.accountName
            systemImage = "cloud"
        case .orphaned:
            title = folder.providerName
            subtitle = "Provider no longer installed"
            systemImage = "exclamationmark.icloud"
            isOrphaned = true
        case .plainFolder:
            title = folder.folderName
            subtitle = "Not a cloud provider"
            systemImage = "folder"
        }
    }

    init(mount: MountLocation) {
        path = mount.path
        title = mount.name
        let source = mount.sourceDescription
        subtitle = source.isEmpty ? mount.fsType : "\(source) (\(mount.fsType))"
        switch mount.kind {
        case .network: systemImage = "network"
        case .fuse, .cloudStorage: systemImage = "cloud"
        case .localVolume: systemImage = "externaldrive"
        }
        kind = mount.kind
    }
}

/// Locations found inside the scanned folder, listed at the top of the scan root's file list the way
/// Finder lists them under Locations: cloud storage providers, or network shares and other volumes.
/// Each can be scanned now and remembered for future scans.
struct LocationsSection: View {
    @Bindable var viewModel: AppViewModel
    let title: String
    let systemImage: String
    let items: [ScanLocationItem]
    @AppStorage private var isExpanded: Bool

    init(viewModel: AppViewModel, title: String, systemImage: String, expandedKey: String, items: [ScanLocationItem]) {
        self.viewModel = viewModel
        self.title = title
        self.systemImage = systemImage
        self.items = items
        _isExpanded = AppStorage(wrappedValue: true, expandedKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Image(systemName: systemImage)
                        .foregroundStyle(GoCleanTheme.accentSky)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text("\(items.count)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                    Spacer()
                    if isExpanded {
                        Text("Include in scans")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            if isExpanded {
                ForEach(items) { item in
                    LocationRow(viewModel: viewModel, item: item)
                }
            }
        }
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(GoCleanTheme.accentSky.opacity(0.06))
        )
    }
}

private struct LocationRow: View {
    @Bindable var viewModel: AppViewModel
    let item: ScanLocationItem
    @State private var isHovered = false

    var body: some View {
        let node = viewModel.node(forPath: item.path)
        let isScanning = viewModel.scanningMountPath == item.path
        let isScanned = node != nil && node?.unscannedMount == nil
        let includedBySettings = viewModel.isIncludedBySettings(item.kind)

        HStack(spacing: 10) {
            Image(systemName: item.systemImage)
                .font(.system(size: 14))
                .foregroundStyle(GoCleanTheme.accentSky)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 6)

            if item.isOrphaned {
                Button("Open in Finder") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: item.path, isDirectory: true))
                }
                .controlSize(.small)
                .help("""
                    The app that made this folder is gone. Open it in Finder, which offers to \
                    remove the folder; it can't be deleted any other way.
                    """)
            }

            Group {
                if isScanning {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("Scanning…")
                    }
                } else if node?.isUnreadable == true {
                    Label("No access", systemImage: "lock.fill")
                        .help("GoClean isn't allowed to read this folder, so its size is unknown and isn't counted.")
                } else if let node, isScanned {
                    Text(ByteFormatting.string(from: node.physicalSize))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                } else if node != nil {
                    Text("Not scanned")
                } else {
                    Text("—")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize()

            Toggle("Include in scans", isOn: Binding(
                get: { includedBySettings || viewModel.includedLocations.contains(item.path) },
                set: { viewModel.setLocation(path: item.path, included: $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .disabled(includedBySettings)
            .help(toggleHelp(includedBySettings: includedBySettings, isScanning: isScanning))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? GoCleanTheme.accentSky.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture {
            guard let node else { return }
            viewModel.zoomTo(node: node)
        }
        .help(isScanned ? "Open \(item.folderName)" : "Scan \(item.folderName) into these results")
    }

    private func toggleHelp(includedBySettings: Bool, isScanning: Bool) -> String {
        if includedBySettings {
            return "Included by Settings ▸ Include network & cloud mounts"
        }
        if isScanning {
            return "Turn off to stop scanning \(item.title) and leave it out of future scans"
        }
        if viewModel.isScanningDisk {
            return "Include \(item.title) in every scan. The scan that's running picks up the change."
        }
        return "Include \(item.title) in every scan. Turning this on scans it now."
    }
}
