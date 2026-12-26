@testable import GoClean
import GoCleanCore
import XCTest

/// Collecting every copy of a duplicate file warns, and can still be done.
@MainActor
final class LastCopyTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoCleanLastCopyTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// A view model that has found the same file in each of `folders`, the first being the oldest.
    private func viewModel(copiesIn folders: [String]) throws -> AppViewModel {
        let files = try folders.enumerated().map { index, name in
            let parent = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let file = parent.appendingPathComponent("a.mov")
            try Data("same".utf8).write(to: file)
            let date = Date(timeIntervalSince1970: Double(index) * 1000)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            return DuplicateFileEntry(url: file, size: 4, modificationDate: date, creationDate: date)
        }
        let viewModel = AppViewModel()
        viewModel.duplicateGroups = [DuplicateGroup(sha256: "same", fileSize: 4, files: files)]
        return viewModel
    }

    private func folderItem(_ name: String) -> CleanupItem {
        CleanupItem(url: folder.appendingPathComponent(name), size: 4, bucket: .diskMap, confidence: .review,
                    rationale: "", isDirectory: true)
    }

    func testTheLastCopyCanBeCollectedAndDeleted() async throws {
        let viewModel = try viewModel(copiesIn: ["One", "Two"])
        let files = viewModel.duplicateGroups[0].files
        viewModel.toggleStage(item: files[0].asCleanupItem())
        XCTAssertNil(viewModel.lastCopyWarning)
        viewModel.toggleStage(item: files[1].asCleanupItem())
        XCTAssertEqual(viewModel.lastCopyWarning?.files.map(\.fileName), ["a.mov"])

        await viewModel.executeCollector(mode: .permanentErase)
        for file in files { XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path)) }
        XCTAssertTrue(viewModel.stagedItems.isEmpty)
        XCTAssertNil(viewModel.lastCopyWarning)
    }

    func testTakingACopyBackOutClearsTheWarning() throws {
        let viewModel = try viewModel(copiesIn: ["One", "Two"])
        viewModel.stageItems([folderItem("One"), viewModel.duplicateGroups[0].files[1].asCleanupItem()])
        XCTAssertNotNil(viewModel.lastCopyWarning)
        viewModel.unstage(id: folderItem("One").id)
        XCTAssertNil(viewModel.lastCopyWarning)
    }

    func testSmartSelectKeepsACopyThatIsNotCollectedYet() throws {
        // It would keep the oldest copy, but the folder with that one is already collected.
        let viewModel = try viewModel(copiesIn: ["One", "Two", "Three"])
        viewModel.stageItems([folderItem("One")])
        viewModel.smartStageDuplicates(strategy: .keepOldest)
        XCTAssertNil(viewModel.lastCopyWarning)
        XCTAssertEqual(viewModel.stagedPaths, [folderItem("One").id, viewModel.duplicateGroups[0].files[2].id])
    }

    func testSmartSelectTwiceKeepsACopy() throws {
        let viewModel = try viewModel(copiesIn: ["One", "Two"])
        viewModel.smartStageDuplicates(strategy: .keepOldest)
        viewModel.smartStageDuplicates(strategy: .keepNewest)
        XCTAssertNil(viewModel.lastCopyWarning)
        XCTAssertEqual(viewModel.stagedItems.count, 1)
    }

    private func scan(_ viewModel: AppViewModel, _ name: String) async throws {
        let target = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        viewModel.scanDuplicates(root: target)
        for _ in 0..<200 where viewModel.isScanningDuplicates { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(viewModel.isScanningDuplicates)
    }

    func testScanningAnotherFolderKeepsTheWarning() async throws {
        let viewModel = try viewModel(copiesIn: ["One", "Two"])
        viewModel.stageItems(viewModel.duplicateGroups[0].files.map { $0.asCleanupItem() })
        try await scan(viewModel, "Unrelated")
        XCTAssertTrue(viewModel.duplicateGroups.isEmpty)
        XCTAssertNotNil(viewModel.lastCopyWarning)
    }

    func testACopyDeletedElsewhereDoesNotCountAfterAScan() async throws {
        let viewModel = try viewModel(copiesIn: ["One", "Two"])
        let files = viewModel.duplicateGroups[0].files
        viewModel.stageItems([files[0].asCleanupItem()])
        XCTAssertNil(viewModel.lastCopyWarning)
        try FileManager.default.removeItem(at: files[1].url)
        try await scan(viewModel, "Unrelated")
        XCTAssertNotNil(viewModel.lastCopyWarning)
    }

    func testTheOnlyCopyLeftAfterACleanupStillWarns() async throws {
        let viewModel = try viewModel(copiesIn: ["One", "Two"])
        let files = viewModel.duplicateGroups[0].files
        viewModel.stageItems([files[0].asCleanupItem()])
        await viewModel.executeCollector(mode: .permanentErase)
        XCTAssertTrue(viewModel.duplicateGroups.isEmpty)
        viewModel.stageItems([folderItem("Two")])
        XCTAssertEqual(viewModel.lastCopyWarning?.files.map(\.id), [files[1].id])
    }

    func testTakingOutACopyThatIsMissingKeepsTheWarning() async throws {
        let viewModel = try viewModel(copiesIn: ["One", "Two"])
        let files = viewModel.duplicateGroups[0].files
        viewModel.stageItems(files.map { $0.asCleanupItem() })
        try FileManager.default.removeItem(at: files[1].url)
        try await scan(viewModel, "Unrelated")
        viewModel.unstage(id: files[1].id)
        XCTAssertEqual(viewModel.lastCopyWarning?.files.map(\.id), [files[0].id])
    }

    func testAScanDoesNotBringBackACopyDeletedWhileItRan() async throws {
        let viewModel = try viewModel(copiesIn: ["One", "Two", "Three"])
        let groups = viewModel.duplicateGroups
        let files = groups[0].files
        viewModel.stageItems([files[1].asCleanupItem()])
        await viewModel.executeCollector(mode: .permanentErase)
        // Put back, so that the disk looks as it did when the scan checked it, just before the cleanup.
        try Data("same".utf8).write(to: files[1].url)
        try FileManager.default.setAttributes([.modificationDate: files[1].modificationDate!], ofItemAtPath: files[1].url.path)

        try await viewModel.publishDuplicates(groups)
        XCTAssertEqual(viewModel.duplicateGroups[0].files.map(\.id), [files[0].id, files[2].id])
        viewModel.stageItems([folderItem("One"), folderItem("Three")])
        XCTAssertNotNil(viewModel.lastCopyWarning)
    }

    func testAScanLeavesOutACopyThatIsGoneWhenItEnds() async throws {
        let viewModel = try viewModel(copiesIn: ["One", "Two"])
        let groups = viewModel.duplicateGroups
        try FileManager.default.removeItem(at: groups[0].files[1].url)
        try await viewModel.publishDuplicates(groups)
        XCTAssertTrue(viewModel.duplicateGroups.isEmpty)
        viewModel.stageItems([folderItem("One")])
        XCTAssertNotNil(viewModel.lastCopyWarning)
    }
}
