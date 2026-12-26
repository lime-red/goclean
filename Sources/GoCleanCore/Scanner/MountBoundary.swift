import Darwin
import Foundation
import os

/// Options controlling how far a disk scan reaches beyond the filesystem it starts on.
///
/// By default a scan stays on the scanned filesystem, like `du -x`: mount points it meets
/// (network shares, FUSE/cloud mounts, other volumes) are recorded as unscanned placeholders
/// instead of being walked. Choosing a mount point itself as the scan root always scans it.
public struct ScanOptions: Sendable, Equatable {
    /// Walk into network (NFS, SMB, AFP, WebDAV…) and FUSE mounts. These can be huge and slow.
    public var includeNetworkAndFUSEMounts: Bool
    /// Walk into other local volumes mounted inside the scanned tree (disk images, external drives).
    public var includeOtherLocalVolumes: Bool
    /// Cloud storage folders (`~/Library/CloudStorage/<provider>`) and mount points the user chose to
    /// include in every scan, even while the settings above are off.
    public var includedLocations: Set<String>

    public init(
        includeNetworkAndFUSEMounts: Bool = false,
        includeOtherLocalVolumes: Bool = false,
        includedLocations: Set<String> = []
    ) {
        self.includeNetworkAndFUSEMounts = includeNetworkAndFUSEMounts
        self.includeOtherLocalVolumes = includeOtherLocalVolumes
        self.includedLocations = includedLocations
    }

    public static let `default` = ScanOptions()
}

/// The included locations of a running scan, which can change while it runs. The scanner reads it
/// each time it meets a location, and drops a location that was switched off before the scan ends.
public final class LocationSelection: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Set<String>>

    public init(_ paths: Set<String>) {
        lock = OSAllocatedUnfairLock(initialState: paths)
    }

    public var paths: Set<String> {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }

    public func contains(_ path: String) -> Bool {
        lock.withLock { $0.contains(path) }
    }
}

/// Kind of filesystem found at a mount point inside a scan.
public enum MountKind: String, Sendable, Hashable, Codable {
    case network
    case fuse
    case localVolume
    /// A File Provider folder (Dropbox, OneDrive, Google Drive, S3 clients…) under
    /// `~/Library/CloudStorage`. It lives on the local APFS volume, but listing it can make the
    /// provider fetch listings from the cloud.
    case cloudStorage

    public var displayName: String {
        switch self {
        case .network: return "Network mount"
        case .fuse: return "FUSE / cloud mount"
        case .localVolume: return "Other volume"
        case .cloudStorage: return "Cloud storage"
        }
    }
}

/// A mount point the scanner did not descend into.
public struct SkippedMount: Sendable, Hashable, Identifiable {
    public let path: String
    public let kind: MountKind
    public let fsType: String?

    public var id: String { path }
    public var url: URL { URL(fileURLWithPath: path, isDirectory: true) }

    public init(path: String, kind: MountKind, fsType: String?) {
        self.path = path
        self.kind = kind
        self.fsType = fsType
    }
}

/// A mounted filesystem inside a scanned folder: a network share, FUSE mount or other volume.
public struct MountLocation: Sendable, Hashable, Identifiable {
    public let path: String
    public let kind: MountKind
    public let fsType: String
    public let source: String

    public init(path: String, kind: MountKind, fsType: String, source: String) {
        self.path = path
        self.kind = kind
        self.fsType = fsType
        self.source = source
    }

    public var id: String { path }
    public var name: String { (path as NSString).lastPathComponent }

    /// Where it comes from, as Finder would say it: `nas1:/LightroomBackups`, or `server/share` for an
    /// SMB URL with the user name and percent-escapes removed.
    public var sourceDescription: String {
        var text = source
        if text.hasPrefix("//") {
            text.removeFirst(2)
            if let at = text.firstIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        }
        return text.removingPercentEncoding ?? text
    }
}

/// A File Provider folder under `~/Library/CloudStorage`, named `<Provider>` or `<Provider>-<account>`.
public struct CloudStorageFolder: Sendable, Hashable, Identifiable {
    /// Whether a provider still stands behind the folder.
    public enum Status: Sendable, Hashable {
        /// Its File Provider extension is installed, or GoClean couldn't tell.
        case active
        /// Marked as a File Provider folder, but its extension is gone: the provider was
        /// uninstalled and left the folder behind. Only Finder can clean it up.
        case orphaned(extensionID: String)
        /// No File Provider marker: an ordinary folder someone made here.
        case plainFolder
    }

    /// Reading a folder's File Provider marker (`com.apple.file-provider-domain-id`).
    public enum Marker: Sendable, Equatable {
        /// `<extension bundle id>/<domain id>`.
        case present(String)
        case absent
        case unreadable
    }

    public let path: String
    public let status: Status

    public init(path: String, status: Status = .active) {
        self.path = path
        self.status = status
    }

    /// The status of a folder with this marker, given the installed File Provider extensions
    /// (nil when they couldn't be listed). When in doubt it's `.active`: missing an orphan is
    /// better than calling a live provider dead.
    public static func status(marker: Marker, installedExtensions: Set<String>?) -> Status {
        switch marker {
        case .absent:
            return .plainFolder
        case .unreadable:
            return .active
        case .present(let domainID):
            let extensionID = domainID.split(separator: "/", maxSplits: 1).first.map(String.init) ?? domainID
            guard let installed = installedExtensions, !extensionID.isEmpty else { return .active }
            return installed.contains(extensionID) ? .active : .orphaned(extensionID: extensionID)
        }
    }

    /// The File Provider marker of the folder at `path`.
    public static func marker(atPath path: String) -> Marker {
        let name = "com.apple.file-provider-domain-id"
        let size = getxattr(path, name, nil, 0, 0, 0)
        if size < 0 { return errno == ENOATTR ? .absent : .unreadable }
        var buffer = [UInt8](repeating: 0, count: size)
        let read = getxattr(path, name, &buffer, size, 0, 0)
        guard read >= 0 else { return errno == ENOATTR ? .absent : .unreadable }
        let bytes = buffer.prefix(read).prefix { $0 != 0 }
        guard let text = String(bytes: bytes, encoding: .utf8), !text.isEmpty else { return .unreadable }
        return .present(text)
    }

    /// Bundle ids of the installed File Provider extensions, from `pluginkit`; nil if it fails.
    public static func installedFileProviderExtensions() -> Set<String>? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        process.arguments = ["-m", "-p", "com.apple.fileprovider-nonui"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        let ids = extensionIDs(fromPluginkitOutput: text)
        return ids.isEmpty ? nil : ids
    }

    /// Parses `pluginkit -m` lines such as `     com.getdropbox.dropbox.fileprovider(280.4.5053)`,
    /// which may start with an election mark (`+`, `-`, `!`, `=`, `?`).
    public static func extensionIDs(fromPluginkitOutput text: String) -> Set<String> {
        var ids = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            var token = line.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            if let mark = token.first, "+-!=?".contains(mark) { token.removeFirst() }
            if token.isEmpty, let next = line.split(whereSeparator: \.isWhitespace).dropFirst().first {
                token = String(next)
            }
            if let paren = token.firstIndex(of: "(") { token = String(token[..<paren]) }
            if token.contains(".") { ids.insert(token) }
        }
        return ids
    }

    public var id: String { path }
    public var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    public var folderName: String { (path as NSString).lastPathComponent }

    /// "Google Drive" for `GoogleDrive-name@example.com`.
    public var providerName: String {
        let raw = folderName.split(separator: "-", maxSplits: 1).first.map(String.init) ?? folderName
        let known = ["GoogleDrive": "Google Drive", "OneDrive": "OneDrive", "iCloudDrive": "iCloud Drive"]
        if let name = known[raw] { return name }
        return raw
    }

    /// "name@example.com" for `GoogleDrive-name@example.com`; nil when the folder has no account part.
    public var accountName: String? {
        let parts = folderName.split(separator: "-", maxSplits: 1)
        return parts.count == 2 ? String(parts[1]) : nil
    }
}

/// One entry of the system mount table.
public struct MountInfo: Sendable, Equatable {
    public let mountPath: String
    public let fsType: String
    public let isLocal: Bool
    /// What is mounted, e.g. `nas1:/LightroomBackups` or `//user@server/share`.
    public let source: String
    /// False for mounts Finder hides (`nobrowse`), such as system volumes and automount triggers.
    public let isBrowsable: Bool

    public init(mountPath: String, fsType: String, isLocal: Bool, source: String = "", isBrowsable: Bool = true) {
        self.mountPath = mountPath
        self.fsType = fsType
        self.isLocal = isLocal
        self.source = source
        self.isBrowsable = isBrowsable
    }

    init(statfs s: statfs) {
        self.mountPath = Self.string(fromCTuple: s.f_mntonname)
        self.fsType = Self.string(fromCTuple: s.f_fstypename)
        self.isLocal = (s.f_flags & UInt32(MNT_LOCAL)) != 0
        self.source = Self.string(fromCTuple: s.f_mntfromname)
        self.isBrowsable = (s.f_flags & UInt32(MNT_DONTBROWSE)) == 0
    }

    /// `statfs(2)` of an arbitrary path, describing the filesystem that contains it.
    static func containing(path: String) -> MountInfo? {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        return MountInfo(statfs: s)
    }

    private static func string<T>(fromCTuple tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

/// Mount points indexed by path.
public struct MountTable: Sendable {
    /// APFS data-volume prefix. Mounts made under firmlinked paths such as `/Users` may be reported
    /// with this prefix, while the scanner walks the firmlinked path.
    private static let dataVolumePrefix = "/System/Volumes/Data"

    private let byPath: [String: MountInfo]

    public init(mounts: [MountInfo]) {
        var index: [String: MountInfo] = [:]
        for mount in mounts {
            index[mount.mountPath] = mount
            if mount.mountPath.hasPrefix(Self.dataVolumePrefix + "/") {
                let alias = String(mount.mountPath.dropFirst(Self.dataVolumePrefix.count))
                if index[alias] == nil {
                    index[alias] = mount
                }
            }
        }
        self.byPath = index
    }

    /// Mounts Finder would show (not `nobrowse`, not automount triggers) whose mount point is inside
    /// `folder`, as the paths a scan of `folder` walks. Sorted by name.
    public func browsableMounts(inside folder: String) -> [MountLocation] {
        let prefix = folder == "/" ? "/" : folder + "/"
        var seen = Set<String>()
        var found: [MountLocation] = []
        // `byPath` holds the last mount made on each path, so an NFS share stacked on its autofs
        // trigger shows up as NFS.
        for (path, mount) in byPath
        where path != folder && path.hasPrefix(prefix) && !path.hasPrefix(Self.dataVolumePrefix + "/") {
            guard mount.isBrowsable, mount.fsType != "autofs", mount.fsType != "devfs",
                  !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }),
                  seen.insert(path).inserted else { continue }
            found.append(MountLocation(path: path, kind: MountBoundary.kind(of: mount), fsType: mount.fsType, source: mount.source))
        }
        return found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Reads the current mount table without blocking on unresponsive network mounts (`MNT_NOWAIT`).
    public static func current() -> MountTable {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return MountTable(mounts: []) }
        defer { free(buffer) }
        var mounts: [MountInfo] = []
        mounts.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            mounts.append(MountInfo(statfs: buffer[index]))
        }
        return MountTable(mounts: mounts)
    }

    public func mount(atPath path: String) -> MountInfo? {
        byPath[path]
    }

    /// Whether something is mounted on `path` or anywhere inside it, hidden mounts included.
    func hasMount(atOrBelow path: String) -> Bool {
        byPath.keys.contains { $0 == path || $0.hasPrefix(path + "/") }
    }

    /// Whether `url` is on a network or FUSE mount. The home folder may be on one itself.
    func isOnRemoteMount(_ url: URL, home: URL) -> Bool {
        var path = url.path
        while path != home.path, path != "/", !path.isEmpty {
            if let mount = byPath[path] { return MountBoundary.kind(of: mount) != .localVolume }
            path = (path as NSString).deletingLastPathComponent
        }
        return false
    }

    public var isEmpty: Bool { byPath.isEmpty }
}

/// Decides whether the scanner may cross from one filesystem into another.
public struct MountBoundary: Sendable {
    public enum Decision: Equatable, Sendable {
        case descend
        case skip(MountKind, fsType: String?)
    }

    public let table: MountTable
    /// Devices treated as the scan's own filesystem. For `/` this holds both the APFS system and
    /// data volumes, which are joined by firmlinks.
    public let rootDevices: Set<dev_t>
    public let options: ScanOptions
    /// When set, replaces `options.includedLocations` with a selection that can change mid-scan.
    public let selection: LocationSelection?
    /// Reads a folder's File Provider marker; tests replace it, since real markers can't be set.
    public let cloudMarker: @Sendable (String) -> CloudStorageFolder.Marker

    public init(
        table: MountTable,
        rootDevices: Set<dev_t>,
        options: ScanOptions,
        selection: LocationSelection? = nil,
        cloudMarker: @escaping @Sendable (String) -> CloudStorageFolder.Marker = CloudStorageFolder.marker(atPath:)
    ) {
        self.table = table
        self.rootDevices = rootDevices
        self.options = options
        self.selection = selection
        self.cloudMarker = cloudMarker
    }

    /// Builds the boundary for a scan rooted at `rootPath`, reading the live mount table.
    public static func forScan(
        rootPath: String,
        isSystemRoot: Bool,
        options: ScanOptions,
        selection: LocationSelection? = nil,
        cloudMarker: @escaping @Sendable (String) -> CloudStorageFolder.Marker = CloudStorageFolder.marker(atPath:)
    ) -> MountBoundary {
        var devices = Set<dev_t>()
        var st = stat()
        if stat(rootPath, &st) == 0 {
            devices.insert(st.st_dev)
        }
        if isSystemRoot, stat("/System/Volumes/Data", &st) == 0 {
            devices.insert(st.st_dev)
        }
        return MountBoundary(
            table: MountTable.current(),
            rootDevices: devices,
            options: options,
            selection: selection,
            cloudMarker: cloudMarker
        )
    }

    /// Classifies a mounted filesystem. An unknown filesystem is treated as network, the slow case.
    public static func kind(of mount: MountInfo?) -> MountKind {
        guard let mount else { return .network }
        let type = mount.fsType.lowercased()
        if type.hasPrefix("macfuse") || type.hasPrefix("osxfuse") || type.hasPrefix("fuse") {
            return .fuse
        }
        let networkTypes: Set<String> = ["nfs", "smbfs", "afpfs", "webdav", "ftp", "cifs"]
        if networkTypes.contains(type) || !mount.isLocal {
            return .network
        }
        return .localVolume
    }

    /// Whether the user chose to include this cloud storage folder or mount point, right now.
    public func includesLocation(_ path: String) -> Bool {
        selection?.contains(path) ?? options.includedLocations.contains(path)
    }

    /// Whether a location of this kind at `path` may be scanned, by the settings or its own switch.
    public func crosses(into kind: MountKind, path: String) -> Bool {
        allowsCrossing(into: kind) || includesLocation(path)
    }

    public func allowsCrossing(into kind: MountKind) -> Bool {
        switch kind {
        case .network, .fuse, .cloudStorage: return options.includeNetworkAndFUSEMounts
        case .localVolume: return options.includeOtherLocalVolumes
        }
    }

    /// Decision for a directory entry **before** it is stat'ed: a known mount point that won't be
    /// crossed is skipped without touching it, so a hung network mount can't block the scan.
    public func decisionBeforeStat(path: String) -> Decision {
        guard let mount = table.mount(atPath: path) else { return .descend }
        return decision(for: mount, path: path)
    }

    /// Decision for a directory whose device is known. Catches mounts missing from the table,
    /// such as ones that appeared after the scan started.
    public func decisionAfterStat(
        path: String,
        device: dev_t,
        parentDevice: dev_t,
        mountInfo: () -> MountInfo? = { nil }
    ) -> Decision {
        if isSameFilesystem(device, parentDevice) {
            if isProviderFolder(path: path), !crosses(into: .cloudStorage, path: path) {
                return .skip(.cloudStorage, fsType: nil)
            }
            return .descend
        }
        return decision(for: table.mount(atPath: path) ?? mountInfo(), path: path)
    }

    /// A File Provider domain folder: a direct child of some user's `Library/CloudStorage`.
    /// These are ordinary directories on the same volume, so the device check can't see them.
    public static func isCloudStorageFolder(path: String) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.hasSuffix("/Library/CloudStorage")
    }

    /// A cloud storage folder the scan treats as a cloud location: one in `Library/CloudStorage`
    /// unless it has no File Provider marker at all, which makes it a plain folder someone made
    /// there, scanned like any other. An unreadable marker still counts as a provider.
    public func isProviderFolder(path: String) -> Bool {
        Self.isCloudStorageFolder(path: path) && cloudMarker(path) != .absent
    }

    /// The cloud storage folders of the user whose home folder is `home`, as Finder lists them under
    /// Locations. Reads one directory; the providers' own folders aren't listed.
    /// Each folder's status comes from its File Provider marker and the installed extensions.
    public static func cloudStorageFolders(home: URL) -> [CloudStorageFolder] {
        let base = home.appendingPathComponent("Library/CloudStorage", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? []
        let visible = names.filter { !$0.hasPrefix(".") }
        let installed = visible.isEmpty ? nil : CloudStorageFolder.installedFileProviderExtensions()
        return visible
            .compactMap { name -> CloudStorageFolder? in
                var isDir: ObjCBool = false
                let path = base.appendingPathComponent(name).path
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                    return nil
                }
                let status = CloudStorageFolder.status(
                    marker: CloudStorageFolder.marker(atPath: path),
                    installedExtensions: installed
                )
                return CloudStorageFolder(path: path, status: status)
            }
            .sorted { $0.providerName.localizedCaseInsensitiveCompare($1.providerName) == .orderedAscending }
    }

    func isSameFilesystem(_ lhs: dev_t, _ rhs: dev_t) -> Bool {
        lhs == rhs || (rootDevices.contains(lhs) && rootDevices.contains(rhs))
    }

    private func decision(for mount: MountInfo?, path: String) -> Decision {
        let kind = Self.kind(of: mount)
        if crosses(into: kind, path: path) {
            return .descend
        }
        return .skip(kind, fsType: mount?.fsType)
    }
}
