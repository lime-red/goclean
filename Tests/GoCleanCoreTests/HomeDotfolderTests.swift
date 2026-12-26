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
            ".cursor", ".pyenv"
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
        registered: Set<String> = []
    ) async -> [HomeDotfolder] {
        await HomeDotfolderAnalyzer(
            homeDirectory: home,
            softwareSources: .init(
                applicationDirectories: [apps],
                runningExecutables: { running },
                isRegistered: { registered.contains($0) }
            ),
            toolLocations: .init(commandDirectories: [bin], javaDirectories: [java])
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
