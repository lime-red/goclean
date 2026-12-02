import Darwin
import Foundation
import GoCleanCore
import XCTest

final class MountBoundaryTests: XCTestCase {
    private let nfs = MountInfo(mountPath: "/Users/me/Pictures/nas", fsType: "nfs", isLocal: false)
    private let smb = MountInfo(mountPath: "/Users/me/share", fsType: "smbfs", isLocal: false)
    private let fuse = MountInfo(mountPath: "/Users/me/bucket", fsType: "macfuse", isLocal: true)
    private let image = MountInfo(mountPath: "/Users/me/disk-image", fsType: "apfs", isLocal: true)

    private func boundary(_ options: ScanOptions = .default, rootDevices: Set<dev_t> = [1, 2]) -> MountBoundary {
        MountBoundary(
            table: MountTable(mounts: [nfs, smb, fuse, image]),
            rootDevices: rootDevices,
            options: options
        )
    }

    func testClassifiesFilesystemKinds() {
        XCTAssertEqual(MountBoundary.kind(of: nfs), .network)
        XCTAssertEqual(MountBoundary.kind(of: smb), .network)
        XCTAssertEqual(MountBoundary.kind(of: fuse), .fuse)
        XCTAssertEqual(MountBoundary.kind(of: MountInfo(mountPath: "/x", fsType: "osxfuse", isLocal: false)), .fuse)
        XCTAssertEqual(MountBoundary.kind(of: image), .localVolume)
        // Any non-local filesystem is network, whatever its type name.
        XCTAssertEqual(MountBoundary.kind(of: MountInfo(mountPath: "/x", fsType: "somefs", isLocal: false)), .network)
        // Unknown counts as the slow case.
        XCTAssertEqual(MountBoundary.kind(of: nil), .network)
    }

    func testDefaultOptionsSkipKnownMountsBeforeStat() {
        let b = boundary()
        XCTAssertEqual(b.decisionBeforeStat(path: nfs.mountPath), .skip(.network, fsType: "nfs"))
        XCTAssertEqual(b.decisionBeforeStat(path: fuse.mountPath), .skip(.fuse, fsType: "macfuse"))
        XCTAssertEqual(b.decisionBeforeStat(path: image.mountPath), .skip(.localVolume, fsType: "apfs"))
        XCTAssertEqual(b.decisionBeforeStat(path: "/Users/me/Documents"), .descend)
    }

    func testOptionsAllowCrossingByKind() {
        let network = boundary(ScanOptions(includeNetworkAndFUSEMounts: true))
        XCTAssertEqual(network.decisionBeforeStat(path: nfs.mountPath), .descend)
        XCTAssertEqual(network.decisionBeforeStat(path: fuse.mountPath), .descend)
        XCTAssertEqual(network.decisionBeforeStat(path: image.mountPath), .skip(.localVolume, fsType: "apfs"))

        let volumes = boundary(ScanOptions(includeOtherLocalVolumes: true))
        XCTAssertEqual(volumes.decisionBeforeStat(path: nfs.mountPath), .skip(.network, fsType: "nfs"))
        XCTAssertEqual(volumes.decisionBeforeStat(path: image.mountPath), .descend)
    }

    func testIncludedLocationIsCrossedWithoutTheGlobalSetting() {
        let b = boundary(ScanOptions(includedLocations: [nfs.mountPath]))
        XCTAssertEqual(b.decisionBeforeStat(path: nfs.mountPath), .descend)
        XCTAssertEqual(b.decisionBeforeStat(path: smb.mountPath), .skip(.network, fsType: "smbfs"))
        XCTAssertEqual(b.decisionAfterStat(path: nfs.mountPath, device: 9, parentDevice: 1), .descend)
    }

    func testBrowsableMountsInsideAFolder() {
        let table = MountTable(mounts: [
            MountInfo(mountPath: "/Users/me/Pictures/nas", fsType: "autofs", isLocal: true, source: "map -static", isBrowsable: false),
            MountInfo(mountPath: "/Users/me/Pictures/nas", fsType: "nfs", isLocal: false, source: "nas1:/Photos"),
            MountInfo(mountPath: "/Users/me/share", fsType: "smbfs", isLocal: false, source: "//me@server.local/Media%20Files"),
            MountInfo(mountPath: "/Users/me/.hidden/x", fsType: "nfs", isLocal: false, source: "a:/b"),
            MountInfo(mountPath: "/Volumes/.timemachine/tm", fsType: "smbfs", isLocal: false, source: "//tm", isBrowsable: false),
            MountInfo(mountPath: "/Volumes/External", fsType: "apfs", isLocal: true, source: "/dev/disk5s1"),
            MountInfo(mountPath: "/", fsType: "apfs", isLocal: true, source: "/dev/disk3s1s1"),
        ])

        let home = table.browsableMounts(inside: "/Users/me")
        XCTAssertEqual(home.map(\.name), ["nas", "share"])
        XCTAssertEqual(home.map(\.kind), [.network, .network])
        XCTAssertEqual(home.map(\.sourceDescription), ["nas1:/Photos", "server.local/Media Files"])

        XCTAssertEqual(table.browsableMounts(inside: "/").map(\.path),
                       ["/Volumes/External", "/Users/me/Pictures/nas", "/Users/me/share"])
    }

    func testDeviceChangeIsABoundary() {
        let b = boundary()
        // Same device as the parent: an ordinary folder.
        XCTAssertEqual(b.decisionAfterStat(path: "/Users/me/a", device: 1, parentDevice: 1), .descend)
        // Both devices belong to the scan root (APFS system + data volumes joined by firmlinks).
        XCTAssertEqual(b.decisionAfterStat(path: "/Users", device: 2, parentDevice: 1), .descend)
        // A device change at a path missing from the table falls back to the supplied statfs info.
        XCTAssertEqual(
            b.decisionAfterStat(path: "/Users/me/new-mount", device: 9, parentDevice: 1, mountInfo: {
                MountInfo(mountPath: "/Users/me/new-mount", fsType: "smbfs", isLocal: false)
            }),
            .skip(.network, fsType: "smbfs")
        )
        // No information at all: treated as network.
        XCTAssertEqual(b.decisionAfterStat(path: "/Users/me/unknown", device: 9, parentDevice: 1), .skip(.network, fsType: nil))
    }

    func testInsideACrossedMountIsNotABoundaryAgain() {
        let b = boundary(ScanOptions(includeNetworkAndFUSEMounts: true))
        XCTAssertEqual(b.decisionAfterStat(path: nfs.mountPath, device: 7, parentDevice: 1), .descend)
        // Folders inside the NFS share have the share's device, same as their parent.
        XCTAssertEqual(b.decisionAfterStat(path: nfs.mountPath + "/2024", device: 7, parentDevice: 7), .descend)
    }

    func testDataVolumePrefixIsAliased() {
        let table = MountTable(mounts: [
            MountInfo(mountPath: "/System/Volumes/Data/Users/me/nas", fsType: "nfs", isLocal: false),
            MountInfo(mountPath: "/System/Volumes/Data", fsType: "apfs", isLocal: true)
        ])
        XCTAssertEqual(table.mount(atPath: "/Users/me/nas")?.fsType, "nfs")
        XCTAssertEqual(table.mount(atPath: "/System/Volumes/Data/Users/me/nas")?.fsType, "nfs")
        XCTAssertNil(table.mount(atPath: ""))
    }

    func testLiveMountTableContainsRoot() {
        let table = MountTable.current()
        XCTAssertFalse(table.isEmpty)
        XCTAssertNotNil(table.mount(atPath: "/"))
    }

    func testScanOfPlainFolderReportsNoSkippedMounts() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoCleanMountTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: dir.appendingPathComponent("a/b/file.bin"))
        defer { try? FileManager.default.removeItem(at: dir) }

        var final: ScanProgress?
        for try await progress in ConcurrentScanEngine().scan(url: dir) where progress.isComplete {
            final = progress
        }
        let result = try XCTUnwrap(final)
        XCTAssertEqual(result.skippedMounts, [])
        XCTAssertEqual(result.rootNode?.fileCount, 1)
        XCTAssertNil(result.rootNode?.children.first?.unscannedMount)
        XCTAssertEqual(result.completedTopLevelIDs.count, 1)
    }

    func testScanOfFolderWithOnlyFilesCompletes() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoCleanFlatTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: dir.appendingPathComponent("only-file.bin"))
        defer { try? FileManager.default.removeItem(at: dir) }

        var final: ScanProgress?
        for try await progress in ConcurrentScanEngine().scan(url: dir) where progress.isComplete {
            final = progress
        }
        XCTAssertEqual(try XCTUnwrap(final).rootNode?.fileCount, 1)
    }

    func testCloudStorageFoldersAreGatedLikeNetworkMounts() {
        let b = MountBoundary(table: MountTable(mounts: []), rootDevices: [1], options: .default)
        let s3 = "/Users/me/Library/CloudStorage/S3-S3"
        XCTAssertEqual(b.decisionAfterStat(path: s3, device: 1, parentDevice: 1), .skip(.cloudStorage, fsType: nil))
        // Inside a cloud folder (a scan rooted there) and the CloudStorage folder itself are walked.
        XCTAssertEqual(b.decisionAfterStat(path: s3 + "/bucket", device: 1, parentDevice: 1), .descend)
        XCTAssertEqual(b.decisionAfterStat(path: "/Users/me/Library/CloudStorage", device: 1, parentDevice: 1), .descend)

        let on = MountBoundary(table: MountTable(mounts: []), rootDevices: [1],
                               options: ScanOptions(includeNetworkAndFUSEMounts: true))
        XCTAssertEqual(on.decisionAfterStat(path: s3, device: 1, parentDevice: 1), .descend)
    }

    func testIncludedCloudFolderIsScannedWithoutTheGlobalSetting() {
        let s3 = "/Users/me/Library/CloudStorage/S3-S3"
        let dropbox = "/Users/me/Library/CloudStorage/Dropbox"
        let b = MountBoundary(table: MountTable(mounts: []), rootDevices: [1],
                              options: ScanOptions(includedLocations: [dropbox]))
        XCTAssertEqual(b.decisionAfterStat(path: dropbox, device: 1, parentDevice: 1), .descend)
        XCTAssertEqual(b.decisionAfterStat(path: s3, device: 1, parentDevice: 1), .skip(.cloudStorage, fsType: nil))
    }

    func testLocationSelectionCanChangeDuringAScan() {
        let dropbox = "/Users/me/Library/CloudStorage/Dropbox"
        let selection = LocationSelection([])
        let b = MountBoundary(table: MountTable(mounts: [nfs]), rootDevices: [1],
                              options: ScanOptions(includedLocations: [dropbox]), selection: selection)
        // The live selection replaces the locations the scan started with.
        XCTAssertEqual(b.decisionAfterStat(path: dropbox, device: 1, parentDevice: 1), .skip(.cloudStorage, fsType: nil))
        selection.paths = [dropbox, nfs.mountPath]
        XCTAssertEqual(b.decisionAfterStat(path: dropbox, device: 1, parentDevice: 1), .descend)
        XCTAssertEqual(b.decisionBeforeStat(path: nfs.mountPath), .descend)
        XCTAssertTrue(b.crosses(into: .network, path: nfs.mountPath))
        selection.paths = []
        XCTAssertFalse(b.crosses(into: .network, path: nfs.mountPath))
    }

    func testScanFollowsTheLiveLocationSelection() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoCleanSelectionTests-\(UUID().uuidString)", isDirectory: true)
        let cloud = dir.appendingPathComponent("Library/CloudStorage", isDirectory: true)
        for name in ["Dropbox", "OneDrive"] {
            try FileManager.default.createDirectory(at: cloud.appendingPathComponent("\(name)/sub"), withIntermediateDirectories: true)
            try Data(repeating: 1, count: 4096).write(to: cloud.appendingPathComponent("\(name)/sub/file.bin"))
        }
        defer { try? FileManager.default.removeItem(at: dir) }
        let dropbox = cloud.appendingPathComponent("Dropbox").standardizedFileURL.path
        let oneDrive = cloud.appendingPathComponent("OneDrive").standardizedFileURL.path

        var final: ScanProgress?
        let scan = ConcurrentScanEngine(cloudMarker: { _ in .present("com.example.fileprovider/x") }).scan(
            url: dir,
            options: ScanOptions(includedLocations: [oneDrive]),
            selection: LocationSelection([dropbox])
        )
        for try await progress in scan where progress.isComplete {
            final = progress
        }
        let root = try XCTUnwrap(try XCTUnwrap(final).rootNode)
        XCTAssertEqual(root.fileCount, 1)
        XCTAssertNil(root.descendant(atPath: dropbox)?.unscannedMount)
        XCTAssertEqual(root.descendant(atPath: oneDrive)?.unscannedMount, .cloudStorage)
        XCTAssertEqual(final?.skippedMounts.map(\.path), [oneDrive])
    }

    func testCloudStorageFolderNames() {
        let google = CloudStorageFolder(path: "/Users/me/Library/CloudStorage/GoogleDrive-me@example.com")
        XCTAssertEqual(google.providerName, "Google Drive")
        XCTAssertEqual(google.accountName, "me@example.com")
        let dropbox = CloudStorageFolder(path: "/Users/me/Library/CloudStorage/Dropbox")
        XCTAssertEqual(dropbox.providerName, "Dropbox")
        XCTAssertNil(dropbox.accountName)
    }

    func testPlainFolderInCloudStorageIsScannedLikeAnyFolder() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoCleanPlainFolderTests-\(UUID().uuidString)", isDirectory: true)
        let plain = dir.appendingPathComponent("Library/CloudStorage/z0r", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 4096).write(to: plain.appendingPathComponent("file.bin"))
        defer { try? FileManager.default.removeItem(at: dir) }

        // The real marker reader: a folder made here has no File Provider marker.
        var final: ScanProgress?
        for try await progress in ConcurrentScanEngine().scan(url: dir, options: ScanOptions()) where progress.isComplete {
            final = progress
        }
        let root = try XCTUnwrap(try XCTUnwrap(final).rootNode)
        XCTAssertEqual(root.fileCount, 1)
        XCTAssertNil(root.descendant(atPath: plain.standardizedFileURL.path)?.unscannedMount)
        XCTAssertEqual(final?.skippedMounts.count, 0)
    }

    func testFreeSpaceFallsBackWhenImportantUsageIsZero() {
        // APFS: important usage includes purgeable space.
        XCTAssertEqual(ConcurrentScanEngine.freeSpace(available: 84, important: 137), 137)
        // exFAT SD card: important usage reported as 0 with 254.8 GB free.
        XCTAssertEqual(ConcurrentScanEngine.freeSpace(available: 254_828_871_680, important: 0), 254_828_871_680)
        XCTAssertEqual(ConcurrentScanEngine.freeSpace(available: 500, important: nil), 500)
        XCTAssertEqual(ConcurrentScanEngine.freeSpace(available: 0, important: 0), 0)
    }

    func testCloudStorageFolderStatusFromItsMarker() {
        let installed: Set<String> = ["com.getdropbox.dropbox.fileprovider", "dk.andersborum.s3.finder"]
        XCTAssertEqual(
            CloudStorageFolder.status(marker: .present("com.getdropbox.dropbox.fileprovider/f8c1"), installedExtensions: installed),
            .active
        )
        XCTAssertEqual(
            CloudStorageFolder.status(marker: .present("com.expandrive.fileprovider/abc"), installedExtensions: installed),
            .orphaned(extensionID: "com.expandrive.fileprovider")
        )
        XCTAssertEqual(CloudStorageFolder.status(marker: .absent, installedExtensions: installed), .plainFolder)
        // When in doubt, a folder counts as a live provider.
        XCTAssertEqual(CloudStorageFolder.status(marker: .unreadable, installedExtensions: installed), .active)
        XCTAssertEqual(
            CloudStorageFolder.status(marker: .present("com.expandrive.fileprovider/abc"), installedExtensions: nil),
            .active
        )
    }

    func testPluginkitOutputParsing() {
        let output = """
                 com.apple.Photos.PhotosFileProvider(12.0)    AF8F    2026-10-08 07:56:13 +0000    /System/Applications/Photos.app
            +    com.getdropbox.dropbox.fileprovider(280.4.5053)
            -com.microsoft.OneDrive-mac.FileProvider(26.189.0928)
             (3 plug-ins)
            """
        XCTAssertEqual(
            CloudStorageFolder.extensionIDs(fromPluginkitOutput: output),
            ["com.apple.Photos.PhotosFileProvider", "com.getdropbox.dropbox.fileprovider", "com.microsoft.OneDrive-mac.FileProvider"]
        )
    }

    func testFolderWithoutAMarkerIsAPlainFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(CloudStorageFolder.marker(atPath: dir.path), .absent)
    }

    func testReplaceChildGraftsSubtreeAndUpdatesTotals() {
        let root = FileNode(name: "me", isDirectory: true, rootBaseURL: URL(fileURLWithPath: "/Users/me"))
        let library = FileNode(name: "Library", isDirectory: true, parent: root)
        let cloud = FileNode(name: "CloudStorage", isDirectory: true, parent: library)
        let placeholder = FileNode(name: "Dropbox", isDirectory: true, unscannedMount: .cloudStorage, parent: cloud)
        let doc = FileNode(name: "a.txt", isDirectory: false, physicalSize: 10, logicalSize: 10, parent: root)
        cloud.children = [placeholder]
        library.children = [cloud]
        root.children = [doc, library]
        root.finalizeTree()
        XCTAssertEqual(root.physicalSize, 10)

        let scanned = FileNode(name: "Dropbox", isDirectory: true,
                               rootBaseURL: URL(fileURLWithPath: "/Users/me/Library/CloudStorage/Dropbox"))
        let file = FileNode(name: "big.bin", isDirectory: false, physicalSize: 500, logicalSize: 500, parent: scanned)
        scanned.children = [file]
        scanned.finalizeTree()

        XCTAssertTrue(cloud.replaceChild(placeholder, with: scanned))
        XCTAssertTrue(scanned.parent === cloud)
        XCTAssertEqual(root.physicalSize, 510)
        XCTAssertEqual(root.fileCount, 2)
        XCTAssertTrue(root.children.first === library, "re-sorted by size")
        XCTAssertEqual(scanned.breadcrumbChain.map(\.name), ["me", "Library", "CloudStorage", "Dropbox"])
        XCTAssertTrue(root.descendant(atPath: "/Users/me/Library/CloudStorage/Dropbox/big.bin") === file)
        XCTAssertEqual(file.url.path, "/Users/me/Library/CloudStorage/Dropbox/big.bin")
    }

    func testCloudOnlyFoldersAreWorkedOutFromTheWholeSubtree() {
        let root = FileNode(name: "Drive", isDirectory: true, rootBaseURL: URL(fileURLWithPath: "/d"))
        let allCloud = FileNode(name: "Trips", isDirectory: true, parent: root)
        let nested = FileNode(name: "2009", isDirectory: true, parent: allCloud)
        nested.children = [
            FileNode(name: "a.jpg", isDirectory: false, logicalSize: 300, isCloudPlaceholder: true, parent: nested),
            FileNode(name: ".DS_Store", isDirectory: false, physicalSize: 4096, logicalSize: 6148, parent: nested),
        ]
        allCloud.children = [nested]

        let mixed = FileNode(name: "Tax", isDirectory: true, parent: root)
        let deep = FileNode(name: "old", isDirectory: true, parent: mixed)
        let local = FileNode(name: "kept.pdf", isDirectory: false, physicalSize: 100, logicalSize: 100, parent: deep)
        deep.children = [local]
        mixed.children = [
            FileNode(name: "b.pdf", isDirectory: false, logicalSize: 50, isCloudPlaceholder: true, parent: mixed),
            deep,
        ]

        let empty = FileNode(name: "Empty", isDirectory: true, parent: root)
        let withUnscanned = FileNode(name: "Shared", isDirectory: true, parent: root)
        withUnscanned.children = [
            FileNode(name: "c.mov", isDirectory: false, logicalSize: 70, isCloudPlaceholder: true, parent: withUnscanned),
            FileNode(name: "mnt", isDirectory: true, unscannedMount: .network, parent: withUnscanned),
        ]
        root.children = [allCloud, mixed, empty, withUnscanned]
        root.finalizeTree()

        XCTAssertTrue(allCloud.isEntirelyCloudOnly, "a .DS_Store doesn't count as downloaded")
        XCTAssertTrue(nested.isEntirelyCloudOnly)
        XCTAssertFalse(mixed.isEntirelyCloudOnly, "a downloaded file two levels down")
        XCTAssertFalse(empty.isEntirelyCloudOnly)
        XCTAssertFalse(withUnscanned.isEntirelyCloudOnly, "unknown contents")
        XCTAssertFalse(root.isEntirelyCloudOnly)
        XCTAssertEqual(mixed.cloudTally, CloudTally(cloudOnlyFiles: 1, downloadedFiles: 1, cloudOnlyBytes: 50))
        XCTAssertEqual(root.cloudTally.cloudOnlyFiles, 3)
        XCTAssertEqual(root.cloudTally.cloudOnlyBytes, 420)

        // Deleting the only downloaded file makes its folders cloud only.
        XCTAssertTrue(root.removeNode(at: URL(fileURLWithPath: "/d/Tax/old/kept.pdf")))
        XCTAssertEqual(mixed.cloudTally.downloadedFiles, 0)
        XCTAssertTrue(mixed.isEntirelyCloudOnly, "only b.pdf is left, and it is cloud only")
        XCTAssertFalse(deep.isEntirelyCloudOnly, "old is empty now")
    }
}
