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
                              options: ScanOptions(includedCloudFolders: [dropbox]))
        XCTAssertEqual(b.decisionAfterStat(path: dropbox, device: 1, parentDevice: 1), .descend)
        XCTAssertEqual(b.decisionAfterStat(path: s3, device: 1, parentDevice: 1), .skip(.cloudStorage, fsType: nil))
    }

    func testCloudStorageFolderNames() {
        let google = CloudStorageFolder(path: "/Users/me/Library/CloudStorage/GoogleDrive-me@example.com")
        XCTAssertEqual(google.providerName, "Google Drive")
        XCTAssertEqual(google.accountName, "me@example.com")
        let dropbox = CloudStorageFolder(path: "/Users/me/Library/CloudStorage/Dropbox")
        XCTAssertEqual(dropbox.providerName, "Dropbox")
        XCTAssertNil(dropbox.accountName)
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
}
