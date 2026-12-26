import GoCleanCore
import SwiftUI

/// Persistent glass bottom staging dock inspired by DaisyDisk's Collector,
/// with Move to Trash as the safe default and Permanent Erase gated by explicit confirmation.
public struct CollectorDockView: View {
    @Bindable public var viewModel: AppViewModel
    @State private var showPermanentEraseConfirm = false
    @State private var showLastCopyTrashConfirm = false
    @State private var showLastCopyList = false

    private static let warningHeight: CGFloat = 50
    private static let spacing: CGFloat = 10
    /// What the last-copy warning adds to the dock's height.
    static let warningSpace = warningHeight + spacing

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        let warning = viewModel.lastCopyWarning
        VStack(spacing: Self.spacing) {
            if viewModel.isCollectorExpanded {
                expandedQueuePanel
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let warning {
                lastCopyBanner(warning)
            }

            dockBar
        }
        // Claim the pointer so the Disk Map underneath doesn't react to hovering the Collector.
        .contentShape(Rectangle())
        .onHover { viewModel.setPointerOverCollector($0) }
        .onDisappear { viewModel.setPointerOverCollector(false) }
        .animation(.spring(response: 0.30, dampingFraction: 0.85), value: viewModel.isCollectorExpanded)
        .confirmationDialog(
            warning?.title ?? "Permanently Erase \(viewModel.stagedItems.count) Items?",
            isPresented: $showPermanentEraseConfirm,
            titleVisibility: .visible
        ) {
            Button("Permanently Erase (\(ByteFormatting.string(from: viewModel.totalStagedBytes)))", role: .destructive) {
                Task { await viewModel.executeCollector(mode: .permanentErase) }
            }
            Button("Move to Trash Instead") {
                Task { await viewModel.executeCollector(mode: .moveToTrash) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(warning?.confirmation(for: .permanentErase)
                 ?? "Permanent Erase skips the macOS Trash and cannot be undone. Move to Trash is recommended if you want the option to recover files.")
        }
    }

    private func lastCopyBanner(_ warning: LastCopyWarning) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 18, weight: .semibold))
            VStack(alignment: .leading, spacing: 1) {
                Text(warning.title)
                    .font(.subheadline.weight(.bold))
                    .truncationMode(.middle)
                Text(warning.detail)
                    .font(.caption)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            Button("Show All") { showLastCopyList = true }
                .fixedSize()
                .popover(isPresented: $showLastCopyList, arrowEdge: .top) { lastCopyList(warning) }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(height: Self.warningHeight)
        .background(Color(red: 0.78, green: 0.12, blue: 0.18), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func lastCopyList(_ warning: LastCopyWarning) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(warning.files) { file in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(file.fileName)
                            .font(.caption.weight(.semibold))
                        Text(file.parentPath)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
        .foregroundStyle(.primary)
        .frame(width: 440, height: min(320, 48 + CGFloat(warning.files.count) * 40))
    }

    private var dockBar: some View {
        GlassCard(padding: 12, cornerRadius: 18) {
            HStack(spacing: 14) {
                Button {
                    viewModel.isCollectorExpanded.toggle()
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(GoCleanTheme.accentCoral.opacity(0.18))
                                .frame(width: 38, height: 38)
                            Image(systemName: "tray.full.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(GoCleanTheme.accentCoral)
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text("Collector")
                                    .font(.headline)
                                Text("\(viewModel.stagedItems.count) \(viewModel.stagedItems.count == 1 ? "item" : "items")")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.08), in: Capsule())
                            }
                            Text("\(ByteFormatting.string(from: viewModel.totalStagedBytes)) staged for cleanup")
                                .lineLimit(1)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Image(systemName: viewModel.isCollectorExpanded ? "chevron.down" : "chevron.up")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)

                        Spacer(minLength: 0)
                    }
                    // The whole area left of the buttons toggles the queue, not just the text and glyphs.
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(viewModel.isCollectorExpanded ? "Hide the staged items" : "Show the staged items")

                Button("Clear") {
                    viewModel.clearCollector()
                }
                .fixedSize()
                .buttonStyle(.bordered)
                .disabled(viewModel.isExecutingCleanup)

                Button {
                    showPermanentEraseConfirm = true
                } label: {
                    Label("Erase…", systemImage: "flame.fill")
                }
                .fixedSize()
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(viewModel.isExecutingCleanup)
                .help("Permanently delete without moving to Trash")

                Button {
                    if viewModel.lastCopyWarning != nil {
                        showLastCopyTrashConfirm = true
                    } else {
                        Task { await viewModel.executeCollector(mode: .moveToTrash) }
                    }
                } label: {
                    if viewModel.isExecutingCleanup {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Cleaning…")
                        }
                    } else {
                        Label("Move to Trash", systemImage: "trash.fill")
                    }
                }
                .fixedSize()
                .buttonStyle(.borderedProminent)
                .tint(GoCleanTheme.accentCoral)
                .controlSize(.large)
                .disabled(viewModel.isExecutingCleanup)
                .confirmationDialog(
                    viewModel.lastCopyWarning?.title ?? "Move \(viewModel.stagedItems.count) Items to the Trash?",
                    isPresented: $showLastCopyTrashConfirm,
                    titleVisibility: .visible
                ) {
                    Button("Move to Trash", role: .destructive) {
                        Task { await viewModel.executeCollector(mode: .moveToTrash) }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(viewModel.lastCopyWarning?.confirmation(for: .moveToTrash)
                         ?? "You can put them back until you empty the Trash.")
                }
            }
        }
    }

    private var expandedQueuePanel: some View {
        GlassCard(padding: 14, cornerRadius: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Staged Cleanup Queue")
                        .font(.subheadline.weight(.bold))
                    Spacer()
                    Text("Protected system paths are automatically blocked by SafetyGuard")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Divider()

                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(viewModel.stagedItems) { item in
                            let failure = viewModel.cleanupFailureReasons[item.id]
                            HStack(spacing: 10) {
                                Image(systemName: failure != nil
                                      ? "exclamationmark.triangle.fill"
                                      : (item.isDirectory ? "folder.fill" : "doc.fill"))
                                    .foregroundStyle(failure != nil ? GoCleanTheme.accentAmber : GoCleanTheme.accentCoral)
                                    .frame(width: 18)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.displayName)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Text(item.url.path)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if let failure {
                                        Text("Not removed: \(failure)")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(GoCleanTheme.accentAmber)
                                            .lineLimit(2)
                                            .textSelection(.enabled)
                                            .help(failure)
                                    }
                                }

                                Spacer()

                                ConfidenceBadge(level: item.confidence)

                                Text(item.bucket.rawValue)
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.primary.opacity(0.06), in: Capsule())

                                Text(ByteFormatting.string(from: item.size))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .frame(width: 72, alignment: .trailing)

                                Button {
                                    viewModel.unstage(id: item.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Remove from Collector")
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
                .frame(maxHeight: 210)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
