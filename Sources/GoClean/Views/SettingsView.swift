import SwiftUI

/// The app's Settings window (GoClean ▸ Settings…, ⌘,).
struct SettingsView: View {
    @Bindable var viewModel: AppViewModel

    var body: some View {
        Form {
            Section {
                Toggle("Include network & cloud mounts", isOn: $viewModel.includeNetworkMounts)
                Text("""
                    When off, disk scans stay on the disk they start on. NFS/SMB shares, FUSE and \
                    cloud-storage mounts and other volumes found inside the scanned folder are listed \
                    as not scanned instead. Turning this on can make scans much slower.

                    To include just some cloud storage providers or network shares, use their switches \
                    under Cloud Storage and Network at the top of the Disk Map's file list. GoClean \
                    remembers them for later scans.
                    """)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Disk Scans")
            }

            Section {
                Picker("Appearance", selection: $viewModel.appearance) {
                    ForEach(AppAppearance.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
            } header: {
                Text("Appearance")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }
}
