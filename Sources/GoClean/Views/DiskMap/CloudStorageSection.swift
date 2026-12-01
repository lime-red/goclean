import GoCleanCore
import SwiftUI

/// The cloud storage providers found in the scanned folder, listed at the top of the scan root's
/// file list the way Finder lists them under Locations. Each can be scanned now and remembered for
/// future scans.
struct CloudStorageSection: View {
    @Bindable var viewModel: AppViewModel
    @AppStorage("GoClean.cloudSectionExpanded") private var isExpanded = true

    var body: some View {
        let folders = viewModel.cloudFolders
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
                    Image(systemName: "cloud")
                        .foregroundStyle(GoCleanTheme.accentSky)
                    Text("Cloud Storage")
                        .font(.subheadline.weight(.semibold))
                    Text("\(folders.count)")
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
                ForEach(folders) { folder in
                    CloudStorageRow(viewModel: viewModel, folder: folder)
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

private struct CloudStorageRow: View {
    @Bindable var viewModel: AppViewModel
    let folder: CloudStorageFolder
    @State private var isHovered = false

    var body: some View {
        let node = viewModel.node(for: folder)
        let isScanning = viewModel.scanningMountPath == folder.path
        let isScanned = node != nil && node?.unscannedMount == nil
        let includedByAll = viewModel.includeNetworkMounts

        HStack(spacing: 10) {
            Image(systemName: "cloud")
                .font(.system(size: 14))
                .foregroundStyle(GoCleanTheme.accentSky)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(folder.providerName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if let account = folder.accountName {
                    Text(account)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 6)

            Group {
                if isScanning {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("Scanning…")
                    }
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
                get: { includedByAll || viewModel.includedCloudFolders.contains(folder.path) },
                set: { viewModel.setCloudFolder(folder, included: $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .disabled(includedByAll || viewModel.isScanningDisk)
            .help(includedByAll
                  ? "All cloud storage is included (Settings ▸ Include network & cloud mounts)"
                  : "Include \(folder.providerName) in every scan. Turning this on scans it now.")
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
        .help(isScanned ? "Open \(folder.folderName)" : "Scan \(folder.folderName) into these results")
    }
}
