import Foundation
@testable import GoCleanCore
import XCTest

/// Hidden folders in a made-up home folder, with a made-up set of installed software.
final class HomeDotfolderTests: XCTestCase {
    private var base: URL!
    private var home: URL { base.appendingPathComponent("Home", isDirectory: true) }
    private var apps: URL { base.appendingPathComponent("Applications", isDirectory: true) }
    private var bin: URL { base.appendingPathComponent("bin", isDirectory: true) }
    private var java: URL { base.appendingPathComponent("Java", isDirectory: true) }

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoCleanDotfolders-\(UUID().uuidString)", isDirectory: true)
        for folder in [home, apps, bin] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    func testEveryFolderInTheTableIsOfferedOnceItsAppIsGone() async throws {
        let expected = [
            ".android", ".vscode", ".gradle", ".cargo", ".rustup", ".npm", ".nvm", ".m2", ".cocoapods", ".docker",
            ".cursor", ".pyenv", ".pnpm-store"
        ]
        for name in expected { try folder(name) }

        let found = await analyze()
        XCTAssertEqual(Set(found.map(\.details.displayName)), Set(expected))
        let safetyGuard = SafetyGuard(homeDirectory: home)
        for dotfolder in found {
            XCTAssertEqual(dotfolder.status, .appNotFound, dotfolder.id)
            XCTAssertNotNil(dotfolder.owner)
            XCTAssertNotNil(dotfolder.details.lastModified)
            XCTAssertGreaterThan(dotfolder.details.size, 0)
            XCTAssertTrue(dotfolder.details.rationale.hasPrefix("You would lose: "))
            let item = try XCTUnwrap(dotfolder.stageableItem)
            XCTAssertTrue(safetyGuard.validate(url: item.url).isAllowed, item.id)
        }
    }

    func testFolderOfAnInstalledAppIsInUseAndCannotBeStaged() async throws {
        try app("Visual Studio Code", id: "com.microsoft.VSCode")
        try file(bin.appendingPathComponent("npm"))
        try folder(".vscode")
        try folder(".npm")
        try folder(".cursor")

        let found = await analyze()
        XCTAssertEqual(statuses(found), [".vscode": .inUse, ".npm": .inUse, ".cursor": .appNotFound])
        XCTAssertEqual(found.compactMap(\.stageableItem).map(\.displayName), [".cursor"])
    }

    func testAnotherAppFromTheSameVendorDoesNotCount() async throws {
        try app("Microsoft Word", id: "com.microsoft.Word")
        try folder(".vscode")
        let found = await analyze()
        XCTAssertEqual(statuses(found), [".vscode": .appNotFound])
    }

    func testAppKnownToLaunchServicesOrRunningCounts() async throws {
        try folder(".vscode")
        try folder(".docker")
        try folder(".cursor")
        let found = await analyze(running: ["/somewhere/colima"], registered: ["com.microsoft.VSCode"])
        XCTAssertEqual(statuses(found), [".vscode": .inUse, ".docker": .inUse, ".cursor": .appNotFound])
    }

    func testLinkLeftByADeletedAppDoesNotCount() async throws {
        try FileManager.default.createSymbolicLink(
            at: bin.appendingPathComponent("code"),
            withDestinationURL: apps.appendingPathComponent("Gone.app/code")
        )
        try folder(".vscode")
        let found = await analyze()
        XCTAssertEqual(statuses(found), [".vscode": .appNotFound])
    }

    func testFolderHoldingTheToolItselfIsInUse() async throws {
        try file(home.appendingPathComponent(".cargo/bin/ripgrep"))
        try file(home.appendingPathComponent(".nvm/nvm.sh"))
        try file(home.appendingPathComponent(".pyenv/libexec/pyenv"))
        let found = await analyze()
        XCTAssertEqual(statuses(found), [".cargo": .inUse, ".nvm": .inUse, ".pyenv": .inUse])
    }

    func testJavaKeepsGradleAndMavenInUse() async throws {
        try file(java.appendingPathComponent("temurin.jdk/release"))
        try folder(".gradle")
        try folder(".m2")
        try folder(".android")
        let found = await analyze()
        XCTAssertEqual(statuses(found), [".gradle": .inUse, ".m2": .inUse, ".android": .appNotFound])
    }

    func testFolderOutsideTheTableIsUnknownAndCannotBeStaged() async throws {
        try folder(".mystery")
        try folder("NotHidden")
        try file(home.appendingPathComponent(".a-file"))
        let found = await analyze()
        XCTAssertEqual(statuses(found), [".mystery": .unknown])
        XCTAssertNil(found.first?.stageableItem)
        XCTAssertNil(found.first?.owner)
    }

    func testNodeVersionsInstalledWithNvmKeepItInUse() async throws {
        // Homebrew keeps nvm.sh outside ~/.nvm, and nvm is a shell function, not a program.
        try file(home.appendingPathComponent(".nvm/versions/node/v22.0.0/bin/node"))
        let found = await analyze()
        XCTAssertEqual(statuses(found), [".nvm": .inUse])
    }

    func testCocoaPodsInstalledAsAUserGemIsInUse() async throws {
        try folder(".cocoapods")
        for gems in [".gem/ruby/3.3.0", ".local/share/gem/ruby/3.4.0", ".rvm/gems/ruby-3.3.0"] {
            let pod = home.appendingPathComponent(gems).appendingPathComponent("bin/pod")
            try file(pod)
            let live = HomeDotfolderAnalyzer.ToolLocations.live(home: home)
            // Only the made-up home folder's part, whatever is installed on this Mac.
            let inHome = live.commandDirectories.filter { $0.path.contains(base.lastPathComponent) }
            let found = await analyze(commandDirectories: inHome)
            XCTAssertEqual(statuses(found)[".cocoapods"], .inUse, gems)
            try FileManager.default.removeItem(at: pod)
        }
        let found = await analyze(commandDirectories: [])
        XCTAssertEqual(statuses(found)[".cocoapods"], .appNotFound)
    }

    func testEmptyFoldersAreListedButUnreadableOnesAreNot() async throws {
        for name in [".gradle", ".mystery", ".npm"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let locked = home.appendingPathComponent(".npm").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        let found = await analyze()
        XCTAssertEqual(statuses(found), [".gradle": .appNotFound, ".mystery": .unknown])
        XCTAssertTrue(found.allSatisfy { $0.details.lastModified != nil })
    }

    func testFoldersThatAreOrHoldMountsAreNotListed() async throws {
        for name in [".remote", ".gradle", ".gradle-other", ".cursor"] { try folder(name) }
        let mounts = MountTable(mounts: [
            MountInfo(mountPath: home.path + "/.remote", fsType: "smbfs", isLocal: false, isBrowsable: false),
            MountInfo(mountPath: "/System/Volumes/Data" + home.path + "/.gradle/share", fsType: "macfuse", isLocal: false),
            MountInfo(mountPath: "/", fsType: "apfs", isLocal: true)
        ])
        let found = await analyze(mounts: mounts)
        XCTAssertEqual(statuses(found), [".gradle-other": .unknown, ".cursor": .appNotFound])
    }

    func testToolsOnANetworkShareAreNotReadAndLeaveTheStatusOpen() async throws {
        try file(home.appendingPathComponent(".gem/ruby/3.3.0/bin/pod"))
        try file(home.appendingPathComponent("bin/npm"))
        for name in [".cocoapods", ".npm", ".cursor"] { try folder(name) }
        func share(_ path: String, local: Bool = false) -> MountInfo {
            MountInfo(mountPath: home.path + path, fsType: local ? "apfs" : "smbfs", isLocal: local)
        }
        func live(_ mounts: [MountInfo]) -> HomeDotfolderAnalyzer.ToolLocations {
            var found = HomeDotfolderAnalyzer.ToolLocations.live(home: home, mounts: MountTable(mounts: mounts))
            found.commandDirectories.removeAll { !$0.path.contains(base.lastPathComponent) }
            found.javaDirectories = []
            return found
        }

        let onShare = live([share("/.gem")])
        XCTAssertTrue(onShare.isIncomplete)
        XCTAssertFalse(onShare.commandDirectories.contains { $0.path.contains("/.gem/") })
        let open = statuses(await analyze(tools: onShare))
        XCTAssertEqual(open[".cocoapods"], .unknown)
        XCTAssertEqual(open[".cursor"], .unknown)
        XCTAssertEqual(open[".npm"], .inUse)

        // Another local disk is read, and so is a home folder that is on a share itself.
        for mounts in [[share("/.gem", local: true)], [share("")], []] {
            let tools = live(mounts)
            XCTAssertFalse(tools.isIncomplete)
            let all = statuses(await analyze(tools: tools))
            XCTAssertEqual(all[".cocoapods"], .inUse)
            XCTAssertEqual(all[".cursor"], .appNotFound)
        }
    }

    func testSoftwareIndexDoesNotReadShares() async throws {
        let mounts = MountTable(mounts: [".local/bin", "Applications", "Library/LaunchAgents"].map {
            MountInfo(mountPath: home.path + "/" + $0, fsType: "smbfs", isLocal: false)
        })
        let live = InstalledSoftwareIndex.Sources.live(home: home)
        let (sources, skippedAny) = HomeDotfolderAnalyzer.localSources(live, home: home, mounts: mounts)
        XCTAssertTrue(skippedAny)
        let read = sources.applicationDirectories + sources.launchAgentDirectories + sources.toolDirectories + sources.systemDirectories
        XCTAssertEqual(read.map(\.path).filter { $0.hasPrefix(home.path) }, [])
        XCTAssertEqual(sources.applicationDirectories.first?.path, "/Applications")

        // Nothing is on a share: every place with apps is read, and the tools are left to the other check.
        let all = HomeDotfolderAnalyzer.localSources(live, home: home, mounts: MountTable(mounts: []))
        XCTAssertFalse(all.skippedAny)
        XCTAssertEqual(all.sources.applicationDirectories, live.applicationDirectories)
        XCTAssertEqual(all.sources.launchAgentDirectories, live.launchAgentDirectories)
        XCTAssertEqual(all.sources.toolDirectories, [])
    }

    func testAppOnAShareLeavesTheStatusOpen() async throws {
        try app("Visual Studio Code", id: "com.microsoft.VSCode")
        try folder(".vscode")
        let share = MountInfo(mountPath: apps.path, fsType: "smbfs", isLocal: false)
        let onShare = await analyze(mounts: MountTable(mounts: [share]))
        XCTAssertEqual(statuses(onShare), [".vscode": .unknown])
        let local = await analyze()
        XCTAssertEqual(statuses(local), [".vscode": .inUse])
    }

    // MARK: - Together with the other rows

    func testDuplicatesInsideADeletedFolderAreGoneToo() {
        func group(_ paths: [String]) -> DuplicateGroup {
            DuplicateGroup(sha256: "x", fileSize: 1, files: paths.map {
                DuplicateFileEntry(url: URL(fileURLWithPath: $0), size: 1, modificationDate: nil, creationDate: nil)
            })
        }
        let deleted: Set<String> = ["/Users/me/.vscode"]
        let gone = { deleted.contains($0) || deleted.containsFolder(above: $0) }
        XCTAssertNil(group(["/Users/me/.vscode/a", "/Users/me/Documents/a"]).removing(where: gone))
        let left = group(["/Users/me/.vscode/a", "/Users/me/Documents/a", "/Users/me/b"]).removing(where: gone)
        XCTAssertEqual(left?.files.map(\.id), ["/Users/me/Documents/a", "/Users/me/b"])
    }

    func testCacheRowsForADotfolderItselfAreLeftOut() {
        func item(_ path: String) -> CleanupItem {
            CleanupItem(url: home.appendingPathComponent(path), size: 1, bucket: .devAndAppCaches, confidence: .high, isDirectory: true)
        }
        let kept = HomeDotfolder.removingDotfolders(
            from: [item(".pnpm-store"), item(".gradle"), item(".gradle/caches"), item("Code/.gradle"), item("Library/Caches/pip")],
            home: home
        )
        XCTAssertEqual(kept.map(\.id), [".gradle/caches", "Code/.gradle", "Library/Caches/pip"].map { home.path + "/" + $0 })
    }

    func testCollectedFolderIsNoLongerStageableOnceItsAppIsBackOrItIsProtected() async throws {
        for name in [".vscode", ".cursor", ".gradle"] { try folder(name) }
        let first = await analyze()
        let other = CleanupItem(url: home.appendingPathComponent(".mystery/cache"), size: 1, bucket: .devAndAppCaches, confidence: .high)
        let staged = first.compactMap(\.stageableItem) + [other]
        XCTAssertEqual(staged.count, 4)
        XCTAssertEqual(HomeDotfolder.noLongerStageable(among: staged, current: first), [])

        try app("Visual Studio Code", id: "com.microsoft.VSCode")
        try link(".config", to: ".cursor")
        let second = await analyze()
        let dropped = HomeDotfolder.noLongerStageable(among: staged, current: second)
        XCTAssertEqual(Set(dropped.map(\.displayName)), [".vscode", ".cursor"])
    }

    func testCacheInsideACollectedFolderIsCountedOnce() async throws {
        try folder(".npm")
        let found = await analyze()
        let npm = try XCTUnwrap(found.first?.stageableItem)
        func cache(_ path: String) -> CleanupItem {
            CleanupItem(url: home.appendingPathComponent(path), size: 1_000, bucket: .devAndAppCaches, confidence: .high)
        }
        XCTAssertEqual(HomeDotfolder.totalBytes(of: [cache(".npm/_cacache"), npm, cache(".npmother/cache")]), npm.size + 1_000)
        XCTAssertEqual(HomeDotfolder.totalBytes(of: [cache(".npm/_cacache"), cache(".npm")]), 2_000)
    }

    func testFindingAFolderAbove() {
        let folders: Set<String> = ["/Users/me/.npm"]
        XCTAssertTrue(folders.containsFolder(above: "/Users/me/.npm/_cacache/tmp"))
        XCTAssertFalse(folders.containsFolder(above: "/Users/me/.npm"))
        XCTAssertFalse(folders.containsFolder(above: "/Users/me/.npmother/x"))
        XCTAssertFalse(folders.containsFolder(above: ""))
        XCTAssertFalse(Set<String>().containsFolder(above: "/Users/me/.npm/x"))
    }

    // MARK: - Protected

    private let requiredProtected = [
        ".ssh", ".gnupg", ".aws", ".kube", ".config", ".claude", ".codex", ".local", ".gitconfig", ".zshrc",
        ".zprofile", ".zshenv", ".bashrc", ".bash_profile", ".profile"
    ]

    func testProtectedNamesAreNeverListedEvenIfTheTableHasThem() async throws {
        for name in requiredProtected { try folder(name) }
        try folder(".Trash")
        let table = requiredProtected.map { HomeDotfolderAnalyzer.Entry(folder: $0, owner: "Nothing", loss: "") }
        let found = await analyze(table: table)
        XCTAssertEqual(statuses(found), [:])
    }

    func testLinkToAProtectedFolderIsNeverListed() async throws {
        for name in requiredProtected {
            try folder(name)
            try? FileManager.default.removeItem(at: home.appendingPathComponent(".android"))
            try link(".android", to: name)
            let found = await analyze()
            XCTAssertEqual(statuses(found), [:], name)
        }
    }

    func testFolderThatAProtectedNameLinksIntoIsNeverListed() async throws {
        try folder(".vscode")
        try folder(".android/shared")
        try folder(".cursor")
        try link(".config", to: ".vscode")
        try link(".zshrc", to: ".android/shared/data.bin")
        let found = await analyze()
        XCTAssertEqual(statuses(found), [".cursor": .appNotFound])
    }

    // MARK: - Helpers

    private func analyze(
        table: [HomeDotfolderAnalyzer.Entry] = HomeDotfolderAnalyzer.table,
        running: [String] = [],
        registered: Set<String> = [],
        commandDirectories: [URL]? = nil,
        tools: HomeDotfolderAnalyzer.ToolLocations? = nil,
        mounts: MountTable = MountTable(mounts: [])
    ) async -> [HomeDotfolder] {
        await HomeDotfolderAnalyzer(
            homeDirectory: home,
            softwareSources: .init(
                applicationDirectories: [apps],
                runningExecutables: { running },
                isRegistered: { registered.contains($0) }
            ),
            toolLocations: tools ?? .init(commandDirectories: commandDirectories ?? [bin], javaDirectories: [java]),
            mounts: { mounts }
        ).analyze(table: table)
    }

    private func statuses(_ found: [HomeDotfolder]) -> [String: HomeDotfolder.Status] {
        Dictionary(uniqueKeysWithValues: found.map { ($0.details.displayName, $0.status) })
    }

    private func file(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 16_384).write(to: url)
    }

    private func folder(_ name: String) throws {
        try file(home.appendingPathComponent(name).appendingPathComponent("data.bin"))
    }

    private func link(_ name: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(
            at: home.appendingPathComponent(name),
            withDestinationURL: home.appendingPathComponent(target)
        )
    }

    private func app(_ name: String, id: String) throws {
        let contents = apps.appendingPathComponent("\(name).app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: NSDictionary = ["CFBundleIdentifier": id]
        XCTAssertTrue(plist.write(to: contents.appendingPathComponent("Info.plist"), atomically: true))
    }
}
