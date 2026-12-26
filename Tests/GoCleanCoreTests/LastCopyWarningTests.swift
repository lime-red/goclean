@testable import GoCleanCore
import XCTest

final class LastCopyWarningTests: XCTestCase {
    private func group(_ paths: [String]) -> DuplicateGroup {
        DuplicateGroup(sha256: paths.joined(), fileSize: 1, files: paths.map {
            DuplicateFileEntry(url: URL(fileURLWithPath: $0), size: 1, modificationDate: nil, creationDate: nil)
        })
    }

    private func warning(_ groups: [[String]], collected: Set<String>) -> LastCopyWarning? {
        LastCopyWarning(groups: groups.map(group), collectedPaths: collected)
    }

    func testWarnsWhenEveryCopyIsCollected() {
        let paths = ["/Users/me/Old/a.mov", "/Users/me/Movies/a.mov"]
        XCTAssertEqual(warning([paths], collected: Set(paths))?.fileNames, ["a.mov"])
    }

    func testCountsCopiesInsideCollectedFolders() {
        let paths = ["/Users/me/Old/Project/a.mov", "/Users/me/Movies/a.mov"]
        XCTAssertEqual(warning([paths], collected: ["/Users/me/Old", "/Users/me/Movies/a.mov"])?.fileNames, ["a.mov"])
        XCTAssertEqual(warning([paths], collected: ["/Users/me/Old", "/Users/me/Movies"])?.fileNames, ["a.mov"])
    }

    func testNoWarningWhileACopyIsLeft() {
        let paths = ["/Users/me/Old/a.mov", "/Users/me/Movies/a.mov", "/Users/me/Older/a.mov"]
        XCTAssertNil(warning([paths], collected: []))
        XCTAssertNil(warning([paths], collected: Set(paths.dropLast())))
        // "Old" isn't a folder above "Older".
        XCTAssertNil(warning([paths], collected: ["/Users/me/Old", "/Users/me/Movies"]))
        XCTAssertNil(warning([], collected: ["/Users/me/Old"]))
    }

    func testNamesOnlyTheFilesThatWouldBeGone() {
        let gone = ["/a/one.mov", "/b/one.mov"], kept = ["/a/two.mov", "/c/two.mov"]
        XCTAssertEqual(warning([gone, kept], collected: ["/a", "/b"])?.fileNames, ["one.mov"])
    }

    func testTextNamesTheFilesAndSaysWhatCanBeUndone() throws {
        let one = try XCTUnwrap(warning([["/a/1.mov", "/b/1.mov"]], collected: ["/a", "/b"]))
        XCTAssertEqual(one.title, "No copy will be left of “1.mov”")
        let many = try XCTUnwrap(warning((1...5).map { ["/a/\($0).mov", "/b/\($0).mov"] }, collected: ["/a", "/b"]))
        XCTAssertEqual(many.title, "No copy will be left of 5 files")
        XCTAssertTrue(many.detail.hasPrefix("“1.mov”, “2.mov”, “3.mov” and 2 more."), many.detail)
        XCTAssertTrue(many.confirmation(for: .permanentErase).contains("can't be undone"))
        XCTAssertTrue(many.confirmation(for: .moveToTrash).contains("until you empty the Trash"))
    }
}
