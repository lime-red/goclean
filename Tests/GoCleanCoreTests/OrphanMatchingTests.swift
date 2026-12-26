import Foundation
@testable import GoCleanCore
import XCTest

/// The orphan search on a made-up Library folder and a made-up set of installed software.
final class OrphanMatchingTests: XCTestCase {
    private var base: URL!
    private var home: URL { base.appendingPathComponent("Home", isDirectory: true) }
    private var apps: URL { base.appendingPathComponent("Applications", isDirectory: true) }
    private var agents: URL { home.appendingPathComponent("Library/LaunchAgents", isDirectory: true) }

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoCleanOrphans-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    // MARK: - Apple

    func testAppleDataIsNeverListed() async throws {
        for name in [
            "iCloud", "CloudDocs", "Mobile Documents", "com.apple.TCC", "Apple", "iCloud~com~vendor~notes",
            "iCloud.com.vendor.notes", "group.com.apple.notes", "243LU875E5.groups.com.apple.podcasts",
            "FamilyCircle", "icloudmailagent"
        ] {
            try data("Application Support/\(name)")
        }
        try data("Preferences/group.com.apple.reminders.plist")
        try data("Containers/com.apple.Notes")
        try data("Logs/DiagnosticReports")
        try data("Logs/DiscRecording.log")
        try data("Logs/fsck_hfs.log")
        try data("Caches/EnergyKit")
        try data("Preferences/org.cups.PrintingPrefs.plist")
        try data("Preferences/mbuseragent.plist")
        try data("Group Containers/group.com.apple.notes")
        let system = base.appendingPathComponent("libexec", isDirectory: true)
        try file(system.appendingPathComponent("icloudmailagent"))
        try file(system.appendingPathComponent("FamilyCircle.framework/x"))

        let names = await listed(systemDirectories: [system])
        XCTAssertEqual(names, [:])
    }

    // MARK: - In use

    func testDataOfAnInstalledAppAndItsPartsIsInUse() async throws {
        let app = try install("Notable", id: "com.notable.desktop")
        try bundle(app.appendingPathComponent("Contents/Library/LoginItems/Menu.app"), id: "net.menuthing.agent")
        try bundle(app.appendingPathComponent("Contents/PlugIns/Share.appex"), id: "org.sharekit.ext")
        try bundle(app.appendingPathComponent("Contents/Frameworks/Core.framework"), id: "io.corekit.lib", plist: "Resources/Info.plist")

        try data("Application Support/com.notable.desktop")
        try data("Caches/com.notable.desktop.ShipIt")
        try data("Saved Application State/com.notable.desktop.savedState")
        try data("Application Support/Notable")
        try data("Caches/net.menuthing.agent")
        try data("Containers/org.sharekit.ext")
        try data("Caches/io.corekit.lib")
        try data("Application Support/Menu")
        try data("Application Support/Share")

        let names = await listed()
        XCTAssertEqual(names, [:])
    }

    func testVendorWithOneAppStillInstalledIsInUse() async throws {
        try install("Photo Tool", id: "com.bigvendor.phototool")
        try data("Application Support/com.bigvendor.videotool")
        try data("Preferences/com.bigvendor.updater.plist")
        try data("Application Support/BigVendor")

        let names = await listed()
        XCTAssertEqual(names, [:])
    }

    func testDevelopersOnASharedHostAreNotOneVendor() async throws {
        try install("Mine", id: "io.github.alice.mine")
        try data("Application Support/io.github.alice.other")
        try data("Application Support/io.github.bob.gone")

        let names = await listed()
        XCTAssertEqual(names, ["io.github.bob.gone": .likelyOrphaned])
    }

    func testAppGroupMatchesWithItsPrefixes() {
        var index = InstalledSoftwareIndex(sources: .init(applicationDirectories: []))
        index.addAppGroup("ABCDE12345.com.elsewhere.shared")
        index.addAppGroup("group.org.another.shared")
        XCTAssertTrue(index.isInUse(bundleID: "ABCDE12345.com.elsewhere.shared"))
        XCTAssertTrue(index.isInUse(bundleID: "group.com.elsewhere.shared"))
        XCTAssertTrue(index.isInUse(bundleID: "group.org.another.shared"))
        XCTAssertFalse(index.isInUse(bundleID: "group.org.different.shared"))
    }

    func testAppKnownOnlyToLaunchServicesIsInUse() async throws {
        try data("Application Support/com.faraway.game")
        try data("Caches/com.faraway.game.helper")
        try data("Caches/com.gone.game")
        try data("Application Support/com.faraway.daily.log")
        try data("Preferences/com.faraway.daily.log.plist")

        try data("Caches/net.shortid.helper")

        let names = await listed(isRegistered: { ["com.faraway.game", "net.shortid", "com.faraway.daily.log"].contains($0) })
        XCTAssertEqual(names, ["com.gone.game": .likelyOrphaned])
    }

    func testRunningProgramIsInUse() async throws {
        let app = try bundle(base.appendingPathComponent("Elsewhere/Rover.app"), id: "com.roverco.rover")
        try data("Application Support/syncthingy")
        try data("Application Support/com.roverco.rover")
        try data("Application Support/com.firvale.syncd")

        let running = ["/opt/tools/syncthingy", "/opt/tools/com.firvale.syncd", app.path + "/Contents/MacOS/Rover"]
        let names = await listed(running: { running })
        XCTAssertEqual(names, [:])
    }

    func testLaunchAgentCountsOnlyWhileItsProgramExists() async throws {
        let program = base.appendingPathComponent("tools/backupd")
        try file(program)
        try agent("com.livejob.backup", arguments: [program.path])
        try agent("com.shelljob.run", arguments: ["/bin/sh", program.path])
        try agent("com.deadjob.sync", arguments: ["/Applications/Dead.app/Contents/MacOS/sync"])
        try agent("com.deadshell.run", arguments: ["/bin/sh", "/nowhere/run.sh"])
        try agent("com.makesdir.seed", arguments: ["/bin/mkdir", "-p", "/nowhere/state"])
        try agent("com.manyargs.run", arguments: ["/bin/sh", "/nowhere/run.sh", "--log"])
        try agent("plainlabel", arguments: [program.path])
        for id in ["com.livejob.backup", "com.shelljob.run", "com.deadjob.sync", "com.deadshell.run",
                   "com.makesdir.seed", "com.manyargs.run", "plainlabel"] {
            try data("Application Support/\(id)")
        }

        let names = await listed()
        XCTAssertEqual(names, ["com.deadjob.sync": .likelyOrphaned, "com.deadshell.run": .likelyOrphaned])
    }

    // MARK: - What remains

    func testRemainderIsLikelyOrphanedOrUnknownWithReasonAndDate() async throws {
        try install("Keeper", id: "com.keeper.app")
        try data("Application Support/com.ghostcorp.widget")
        try data("Preferences/com.ghostcorp.widget.plist")
        try data("Application Support/Zanzibar")
        try data("Caches/io.sentry")

        let groups = await analyze()
        let byName = Dictionary(uniqueKeysWithValues: groups.map { ($0.bundleHint ?? $0.appName, $0) })
        XCTAssertEqual(byName.mapValues(\.status), [
            "com.ghostcorp.widget": .likelyOrphaned, "Zanzibar": .unknown, "io.sentry": .unknown
        ])

        let orphan = try XCTUnwrap(byName["com.ghostcorp.widget"])
        XCTAssertEqual(orphan.items.count, 2)
        XCTAssertEqual(orphan.bulkSelectableItems.count, 2)
        XCTAssertTrue(orphan.rationale.contains("com.ghostcorp.widget"))
        XCTAssertNotNil(orphan.lastChanged)

        let unknown = try XCTUnwrap(byName["Zanzibar"])
        XCTAssertTrue(unknown.bulkSelectableItems.isEmpty)
        XCTAssertTrue(unknown.rationale.contains("Zanzibar"))
        XCTAssertNotNil(unknown.lastChanged)

        // Neither is presented as safe to delete.
        XCTAssertFalse(groups.flatMap(\.items).contains { $0.confidence == .high })
    }

    func testEachOrphanIsItsOwnGroupTogetherWithItsHelpers() async throws {
        try data("Application Support/io.github.bob.editor")
        try data("Caches/io.github.bob.editor")
        try data("Caches/io.github.bob.editor.ShipIt")
        try data("Application Support/io.github.bob.player")
        try data("Application Support/io.github.bob")
        try data("Application Support/com.gonevendor.suite.one")
        try data("Application Support/com.gonevendor.suite.two")

        let groups = await analyze()
        let counts = Dictionary(uniqueKeysWithValues: groups.map { ($0.bundleHint ?? "", $0.items.count) })
        XCTAssertEqual(counts, [
            "io.github.bob.editor": 3, "io.github.bob.player": 1, "io.github.bob": 1,
            "com.gonevendor.suite.one": 1, "com.gonevendor.suite.two": 1
        ])
        XCTAssertEqual(groups.first { $0.bundleHint == "io.github.bob.editor" }?.appName, "Editor")
    }

    func testUnknownDataIsLeftOutOfOtherListsBulkActions() async throws {
        try data("Caches/Zanzibar")
        try data("Caches/com.ghostcorp.widget")
        let groups = await analyze()
        // Other lists make their own items for the same folders.
        let others = groups.flatMap(\.items).map {
            CleanupItem(url: $0.url, size: $0.size, bucket: .devAndAppCaches, confidence: .high)
        }
        XCTAssertEqual(others.count, 2)
        let allowed = OrphanAppGroup.excludingUnknown(others, in: groups)
        XCTAssertEqual(allowed.map(\.displayName), ["com.ghostcorp.widget"])
    }

    func testFolderOfALibraryManyAppsShareIsUnknown() async throws {
        try data("Caches/com.hackemist.SDImageCache")
        try data("Preferences/com.segment.storage.abc123.plist")
        let names = await listed()
        XCTAssertEqual(names, ["com.hackemist.SDImageCache": .unknown, "com.segment.storage.abc123": .unknown])
    }

    func testContainerNamedWithAUUIDIsJudgedByItsBundleID() async throws {
        try install("Pocket", id: "com.pocketco.pocket")
        try container(UUID().uuidString, owner: "com.pocketco.pocket")
        try container(UUID().uuidString, owner: "com.vanished.phoneapp")
        try container(UUID().uuidString, owner: nil)

        let names = await listed()
        XCTAssertEqual(names, ["com.vanished.phoneapp": .likelyOrphaned])
    }

    func testOnlyFullReverseDNSNamesAreClearBundleIDs() {
        for name in ["com.vendor.app", "org.a-b.c_d", "de.firma.produkt.helfer"] {
            XCTAssertTrue(OrphanAppAnalyzer.isClearBundleID(name), name)
        }
        for name in ["io.sentry", "Some.Thing.Else", "com..app", "My App", "com.vendor.my app", "backup.2024.old"] {
            XCTAssertFalse(OrphanAppAnalyzer.isClearBundleID(name), name)
        }
    }

    // MARK: - The CI machine's own Library

    /// Lists this Mac's real leftovers, in the CI machine only: elsewhere it could make macOS ask
    /// for access to other apps' data.
    func testDryListingOnTheBuildMachineIsEmpty() async throws {
        guard let artifacts = ProcessInfo.processInfo.environment["CI_ARTIFACTS"] else {
            throw XCTSkip("only on the build machine")
        }
        let groups = await OrphanAppAnalyzer().analyze()
        var lines = ["\(groups.count) groups"]
        for group in groups {
            lines.append("[\(group.status.rawValue)] \(group.appName): \(group.rationale)")
            lines += group.items.map { "    \($0.url.path)" }
        }
        let listing = lines.joined(separator: "\n")
        print("== orphan dry listing\n\(listing)\n== end of listing")
        try listing.write(toFile: artifacts + "/orphan-listing.txt", atomically: true, encoding: .utf8)

        // No app has ever been removed from this machine, so whatever is listed is macOS's own or in use.
        XCTAssertTrue(groups.isEmpty, listing)
    }

    // MARK: - Helpers

    private func analyze(
        systemDirectories: [URL] = [],
        running: @escaping @Sendable () -> [String] = { [] },
        isRegistered: @escaping @Sendable (String) -> Bool = { _ in false }
    ) async -> [OrphanAppGroup] {
        await OrphanAppAnalyzer(homeDirectory: home, sources: .init(
            applicationDirectories: [apps],
            launchAgentDirectories: [agents],
            systemDirectories: systemDirectories,
            runningExecutables: running,
            isRegistered: isRegistered
        )).analyze()
    }

    private func listed(
        systemDirectories: [URL] = [],
        running: @escaping @Sendable () -> [String] = { [] },
        isRegistered: @escaping @Sendable (String) -> Bool = { _ in false }
    ) async -> [String: OrphanStatus] {
        let groups = await analyze(systemDirectories: systemDirectories, running: running, isRegistered: isRegistered)
        return Dictionary(uniqueKeysWithValues: groups.map { ($0.bundleHint ?? $0.appName, $0.status) })
    }

    private func file(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 16_384).write(to: url)
    }

    /// Something to find in `~/Library`: a file for a plist, otherwise a folder with a file in it.
    private func data(_ path: String) throws {
        let url = home.appendingPathComponent("Library/\(path)")
        try file(path.hasSuffix(".plist") ? url : url.appendingPathComponent("data.bin"))
    }

    @discardableResult
    private func bundle(_ url: URL, id: String, plist: String = "Contents/Info.plist") throws -> URL {
        let info = url.appendingPathComponent(plist)
        try FileManager.default.createDirectory(at: info.deletingLastPathComponent(), withIntermediateDirectories: true)
        let written = (["CFBundleIdentifier": id] as NSDictionary).write(to: info, atomically: true)
        XCTAssertTrue(written)
        return url
    }

    @discardableResult
    private func install(_ name: String, id: String) throws -> URL {
        try bundle(apps.appendingPathComponent("\(name).app"), id: id)
    }

    private func agent(_ label: String, arguments: [String]) throws {
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let job: NSDictionary = ["Label": label, "ProgramArguments": arguments]
        XCTAssertTrue(job.write(to: agents.appendingPathComponent("\(label).plist"), atomically: true))
    }

    private func container(_ name: String, owner: String?) throws {
        try data("Containers/\(name)")
        guard let owner else { return }
        let url = home.appendingPathComponent("Library/Containers/\(name)/.com.apple.containermanagerd.metadata.plist")
        XCTAssertTrue((["MCMMetadataIdentifier": owner] as NSDictionary).write(to: url, atomically: true))
    }
}
