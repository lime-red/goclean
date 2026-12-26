import Darwin
import Foundation
import GoCleanCore
import os
import XCTest

final class DiskScannerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoCleanScannerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            unlockAll(in: tempDir)
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testScanCalculatesHierarchyHardlinksAndSkipsSymlinkLoops() async throws {
        let fm = FileManager.default
        let subA = tempDir.appendingPathComponent("Alpha", isDirectory: true)
        let subB = tempDir.appendingPathComponent("Beta", isDirectory: true)
        try fm.createDirectory(at: subA, withIntermediateDirectories: true)
        try fm.createDirectory(at: subB, withIntermediateDirectories: true)

        // Create a 64 KB file in Alpha
        let file1 = subA.appendingPathComponent("video.mp4")
        let data64K = Data(repeating: 0xAB, count: 65_536)
        try data64K.write(to: file1)

        // Create a hard link to file1 in Beta — should only be counted ONCE physically
        let hardlink = subB.appendingPathComponent("video-hardlink.mp4")
        try fm.linkItem(at: file1, to: hardlink)

        // Create a unique 32 KB file in Beta
        let file2 = subB.appendingPathComponent("notes.txt")
        let data32K = Data(repeating: 0xCD, count: 32_768)
        try data32K.write(to: file2)

        // Create a recursive symlink loop pointing back to tempDir — must not loop!
        let symlinkLoop = subA.appendingPathComponent("loop-to-root")
        try fm.createSymbolicLink(at: symlinkLoop, withDestinationURL: tempDir)

        let engine = ConcurrentScanEngine()
        var finalProgress: ScanProgress?
        for try await progress in engine.scan(url: tempDir, maxConcurrency: 4) {
            if progress.isComplete {
                finalProgress = progress
            }
        }

        let root = try XCTUnwrap(finalProgress?.rootNode)
        XCTAssertTrue(root.isDirectory)
        XCTAssertEqual(root.children.count, 2) // Alpha and Beta (symlink skipped)

        // Physical size should reflect ~96 KB (64 KB + 32 KB), NOT 160 KB (which would mean hardlink double-counted)
        XCTAssertGreaterThanOrEqual(root.physicalSize, 98_304)
        XCTAssertLessThan(root.physicalSize, 140_000)

        // Verify URL reconstruction from compact parent links
        let alphaNode = try XCTUnwrap(root.children.first { $0.name == "Alpha" })
        XCTAssertEqual(alphaNode.url.standardizedFileURL.path, subA.standardizedFileURL.path)

        // Verify live tree pruning updates root physical size cleanly
        let beforeRemove = root.physicalSize
        let removed = root.removeNode(at: file2)
        XCTAssertTrue(removed)
        XCTAssertLessThan(root.physicalSize, beforeRemove)
    }

    // MARK: - Folders with nothing to descend into

    func testEmptyFolderScansToCompletion() async throws {
        let progress = try await finalScan(of: tempDir)
        let root = try XCTUnwrap(progress.rootNode)
        XCTAssertEqual(root.children.count, 0)
        XCTAssertEqual(root.physicalSize, 0)
        XCTAssertFalse(root.isUnreadable)
    }

    // MARK: - Unreadable folders

    func testUnreadableFoldersAreMarkedAndEmptyOnesAreNot() async throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        try makeFolder("Data", bytes: 32_768)
        try makeFolder("Data/inner/locked", bytes: 65_536)
        try makeFolder("Locked", bytes: 65_536)
        try makeFolder("Zero")
        try lock("Data/inner/locked")
        try lock("Locked")

        let progress = try await finalScan(of: tempDir)
        let root = try XCTUnwrap(progress.rootNode)

        // Unreadable sorts last, after the readable folder that really holds 0 bytes.
        XCTAssertEqual(root.children.map(\.name), ["Data", "Zero", "Locked"])

        let locked = try XCTUnwrap(root.children.last)
        XCTAssertTrue(locked.isUnreadable)
        XCTAssertFalse(locked.hasKnownSize)
        XCTAssertFalse(locked.canBeStaged)
        XCTAssertEqual(locked.unreadableFolderCount, 0)

        let empty = root.children[1]
        XCTAssertFalse(empty.isUnreadable)
        XCTAssertTrue(empty.hasKnownSize)
        XCTAssertTrue(empty.canBeStaged)
        XCTAssertEqual(empty.physicalSize, 0)

        // A readable folder isn't marked itself; it counts the unreadable ones inside.
        let data = root.children[0]
        XCTAssertFalse(data.isUnreadable)
        XCTAssertTrue(data.canBeStaged)
        XCTAssertEqual(data.unreadableFolderCount, 1)
        XCTAssertEqual(root.unreadableFolderCount, 2)
        XCTAssertFalse(root.isUnreadable)

        // Only what could be read is in the totals.
        XCTAssertEqual(root.fileCount, 1)
        XCTAssertEqual(root.physicalSize, data.physicalSize)
        XCTAssertLessThan(root.physicalSize, 65_536)
    }

    func testFolderThatCanBeListedButNotEnteredIsUnreadable() async throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        try makeFolder("ListOnly", bytes: 4_096)
        try lock("ListOnly", mode: 0o444)

        let progress = try await finalScan(of: tempDir)
        let node = try XCTUnwrap(progress.rootNode?.children.first)
        XCTAssertTrue(node.isUnreadable)
    }

    func testUnreadableScanRootIsMarked() async throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        try makeFolder("Locked", bytes: 4_096)
        try lock("Locked")

        let progress = try await finalScan(of: tempDir.appendingPathComponent("Locked"))
        XCTAssertTrue(try XCTUnwrap(progress.rootNode).isUnreadable)
    }

    func testMissingScanRootIsNotCalledUnreadable() async throws {
        let progress = try await finalScan(of: tempDir.appendingPathComponent("Gone"))
        XCTAssertFalse(try XCTUnwrap(progress.rootNode).isUnreadable)
    }

    func testUnreadableCountFollowsRemovalAndRescan() async throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        try makeFolder("A/locked", bytes: 4_096)
        try makeFolder("B/locked", bytes: 4_096)
        try lock("A/locked")
        try lock("B/locked")

        let progress = try await finalScan(of: tempDir)
        let root = try XCTUnwrap(progress.rootNode)
        XCTAssertEqual(root.unreadableFolderCount, 2)

        XCTAssertTrue(root.removeNode(at: tempDir.appendingPathComponent("A")))
        XCTAssertEqual(root.unreadableFolderCount, 1)

        // Unlocked and rescanned on its own, B/locked becomes an ordinary folder.
        try lock("B/locked", mode: 0o755)
        let b = try XCTUnwrap(root.children.first)
        let old = try XCTUnwrap(b.children.first)
        XCTAssertTrue(old.isUnreadable)
        let rescan = try await finalScan(of: tempDir.appendingPathComponent("B/locked"))
        XCTAssertTrue(b.replaceChild(old, with: try XCTUnwrap(rescan.rootNode)))
        XCTAssertEqual(root.unreadableFolderCount, 0)
        XCTAssertGreaterThan(root.physicalSize, 0)
    }

    /// Pauses a one-worker scan part-way, so the live tree has folders in every state.
    func testLiveTreeNeverOffersAnUnreadableFolderForStaging() async throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        for i in 0..<10 {
            try makeFolder("home\(i)/Library/CloudStorage/Provider")
            try makeFolder("home\(i)/locked")
            try lock("home\(i)/locked")
            try makeFolder("locked\(i)")
            try lock("locked\(i)")
        }
        // The scan asks about each cloud folder it meets; hold it at the fifth.
        let seen = OSAllocatedUnfairLock(initialState: Set<String>())
        let gate = DispatchSemaphore(value: 0)
        let engine = ConcurrentScanEngine(cloudMarker: { path in
            let count = seen.withLock { $0.insert(path); return $0.count }
            if count == 5 {
                _ = gate.wait(timeout: .now() + 10)
                gate.signal() // later calls for the same folder pass straight through
            }
            return .absent
        })

        var checkedWhilePaused = false
        var final: ScanProgress?
        for try await progress in engine.scan(url: tempDir, maxConcurrency: 1) {
            if progress.isComplete { final = progress; continue }
            let root = try XCTUnwrap(progress.rootNode)
            for child in root.children where child.name.hasPrefix("locked") {
                XCTAssertFalse(child.canBeStaged, child.name)
                XCTAssertTrue(child.isUnreadable || child.isAwaitingScan, child.name)
            }
            XCTAssertEqual(
                root.unreadableFolderCount,
                root.children.reduce(0) { $0 + ($1.isUnreadable ? 1 : $1.unreadableFolderCount) }
            )
            if !checkedWhilePaused, seen.withLock({ $0.count }) == 5 {
                checkedWhilePaused = true
                // Four homes are done, each with a locked folder inside; others haven't been opened.
                XCTAssertGreaterThanOrEqual(root.unreadableFolderCount, 4)
                XCTAssertTrue(root.children.contains { $0.isAwaitingScan })
                XCTAssertTrue(root.children.contains { $0.name.hasPrefix("home") && $0.canBeStaged })
                gate.signal()
            }
        }
        XCTAssertTrue(checkedWhilePaused)
        let root = try XCTUnwrap(final?.rootNode)
        XCTAssertEqual(root.unreadableFolderCount, 20)
        XCTAssertFalse(root.children.contains { $0.isAwaitingScan })
    }

    /// Switches the cloud folders off while a one-worker scan is held at an ordinary folder, then
    /// looks at the live tree again once the worker has gone past them.
    func testLocationSwitchedOffBeforeItWasReadCannotBeStaged() async throws {
        let count = 20
        var clouds = Set<String>()
        for i in 0..<count {
            try makeFolder("Library/CloudStorage/cloud\(i)", bytes: 4_096)
            clouds.insert(tempDir.appendingPathComponent("Library/CloudStorage/cloud\(i)").standardizedFileURL.path)
            try makeFolder("Library/CloudStorage/home\(i)/Library/CloudStorage/Provider")
        }
        let selection = LocationSelection(clouds)
        let held = OSAllocatedUnfairLock(initialState: Set<String>())
        let gate = DispatchSemaphore(value: 0)
        let engine = ConcurrentScanEngine(cloudMarker: { path in
            guard path.hasSuffix("/Provider") else {
                return path.contains("/cloud") ? .present("com.example.fileprovider/x") : .absent
            }
            let (isNew, reached) = held.withLock { seen -> (Bool, Int) in
                let isNew = seen.insert(path).inserted
                return (isNew, seen.count)
            }
            if isNew, reached == 1 { selection.paths = [] }
            if isNew, reached == count { _ = gate.wait(timeout: .now() + 10) }
            return .absent
        })

        var checkedWhilePaused = false
        let scan = engine.scan(
            url: tempDir.appendingPathComponent("Library/CloudStorage"),
            options: ScanOptions(includedLocations: clouds),
            selection: selection,
            maxConcurrency: 1
        )
        for try await progress in scan {
            if progress.isComplete || checkedWhilePaused { continue }
            guard held.withLock({ $0.count }) == count else { continue }
            checkedWhilePaused = true
            let live = try XCTUnwrap(progress.rootNode).children.filter { $0.name.hasPrefix("cloud") }
            XCTAssertEqual(live.count, count)
            XCTAssertTrue(live.contains { $0.isAwaitingScan })
            for folder in live where folder.physicalSize == 0 {
                XCTAssertFalse(folder.canBeStaged, folder.name)
            }
            gate.signal()
        }
        XCTAssertTrue(checkedWhilePaused)
    }

    func testFindsStagedPathsThatBecameUnreadable() async throws {
        try XCTSkipIf(getuid() == 0, "root can read every folder")
        try makeFolder("a/locked", bytes: 4_096)
        try makeFolder("a/open", bytes: 4_096)
        try lock("a/locked")
        let progress = try await finalScan(of: tempDir)
        let root = try XCTUnwrap(progress.rootNode)
        let base = root.url.standardizedFileURL.path
        XCTAssertEqual(
            root.unreadablePaths(among: ["\(base)/a/open", "\(base)/a/locked", "\(base)/gone", "/elsewhere"]),
            ["\(base)/a/locked"]
        )
    }

    func testFolderWithUnreadableContentsIsNotCalledCloudOnly() {
        let root = FileNode(name: "Cloud", isDirectory: true, children: [
            FileNode(name: "a", isDirectory: false, logicalSize: 10, fileCount: 1, isCloudPlaceholder: true),
            FileNode(name: "locked", isDirectory: true, isUnreadable: true)
        ])
        root.finalizeTree()
        XCTAssertFalse(root.isEntirelyCloudOnly)
    }

    // MARK: - Helpers

    private func finalScan(of url: URL) async throws -> ScanProgress {
        var final: ScanProgress?
        for try await progress in ConcurrentScanEngine().scan(url: url, maxConcurrency: 4) where progress.isComplete {
            final = progress
        }
        return try XCTUnwrap(final)
    }

    private func makeFolder(_ path: String, bytes: Int = 0) throws {
        let folder = tempDir.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if bytes > 0 {
            try Data(repeating: 0xAB, count: bytes).write(to: folder.appendingPathComponent("file.bin"))
        }
    }

    private func lock(_ path: String, mode: Int = 0) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: mode],
            ofItemAtPath: tempDir.appendingPathComponent(path).path
        )
    }

    /// Folders a test locked must be unlocked before they can be removed.
    private func unlockAll(in folder: URL) {
        let fm = FileManager.default
        var pending = [folder.path]
        while let path = pending.popLast() {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            for name in (try? fm.contentsOfDirectory(atPath: path)) ?? [] {
                let child = path + "/" + name
                let type = try? fm.attributesOfItem(atPath: child)[.type] as? FileAttributeType
                if type == .typeDirectory { pending.append(child) }
            }
        }
    }
}
