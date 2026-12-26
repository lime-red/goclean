@testable import GoCleanCore
import XCTest

final class LastCopyWarningTests: XCTestCase {
    private func group(_ paths: [String]) -> DuplicateGroup {
        DuplicateGroup(sha256: paths.joined(), fileSize: 1, files: paths.map {
            DuplicateFileEntry(url: URL(fileURLWithPath: $0), size: 1, modificationDate: nil, creationDate: nil)
        })
    }

    private func warning(_ groups: [[String]], collected: Set<String>) -> LastCopyWarning? {
        var copies = KnownCopies()
        copies.add(groups.map(group))
        return LastCopyWarning(copies: copies, collectedPaths: collected)
    }

    func testEveryFileIsListedHoweverManyThereAre() {
        let groups = (1...41).map { ["/a/\($0).mov", "/b/\($0).mov"] }
        XCTAssertEqual(warning(groups, collected: ["/a", "/b"])?.files.count, 41)
    }

    func testCopiesFoundByDifferentScansCount() {
        func scan(_ hash: String, _ paths: [String]) -> [DuplicateGroup] {
            [DuplicateGroup(sha256: hash, fileSize: 1, files: group(paths).files)]
        }
        var copies = KnownCopies()
        copies.add(scan("x", ["/a/1.mov", "/b/1.mov"]))
        copies.add(scan("x", ["/c/1.mov", "/d/1.mov"]))
        XCTAssertNil(LastCopyWarning(copies: copies, collectedPaths: ["/a", "/b", "/c"]))
        XCTAssertNotNil(LastCopyWarning(copies: copies, collectedPaths: ["/a", "/b", "/c", "/d"]))
        // The file at /d is another one now.
        copies.add(scan("y", ["/d/1.mov", "/e/1.mov"]))
        XCTAssertEqual(LastCopyWarning(copies: copies, collectedPaths: ["/a", "/b", "/c"])?.files.map(\.id), ["/a/1.mov"])
    }

    func testNamesACopyThatIsStillThere() {
        var copies = KnownCopies()
        copies.add([group(["/a/old.mov", "/b/final.mov", "/c/other.mov"])])
        func names(_ gone: Set<String>) -> [String]? {
            copies.setGone(gone)
            return LastCopyWarning(copies: copies, collectedPaths: ["/a", "/b", "/c"])?.files.map(\.fileName)
        }
        XCTAssertEqual(names([]), ["old.mov"])
        XCTAssertEqual(names(["/a/old.mov"]), ["final.mov"])
        XCTAssertEqual(names(["/a/old.mov", "/b/final.mov"]), ["other.mov"])
        // All missing, as when their drive is ejected: the warning has to be there when it is back.
        XCTAssertEqual(names(["/a/old.mov", "/b/final.mov", "/c/other.mov"]), ["old.mov"])
    }

    func testFindsMissingAndChangedCopies() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("GoCleanCopies-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let files = try ["same", "missing", "resized", "touched"].map { name in
            let url = folder.appendingPathComponent(name)
            try Data("abcd".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            return DuplicateFileEntry(url: url, size: 4, modificationDate: date, creationDate: nil)
        }
        var copies = KnownCopies()
        copies.add([DuplicateGroup(sha256: "x", fileSize: 4, files: files)])
        XCTAssertEqual(copies.missingOrChanged(), [])
        try FileManager.default.removeItem(at: files[1].url)
        try Data("longer".utf8).write(to: files[2].url)
        try FileManager.default.setAttributes([.modificationDate: date + 60], ofItemAtPath: files[3].url.path)
        XCTAssertEqual(copies.missingOrChanged(), Set(files.dropFirst().map(\.id)))
    }

    func testWarnsWhenEveryCopyIsCollected() {
        let paths = ["/Users/me/Old/a.mov", "/Users/me/Movies/a.mov"]
        XCTAssertEqual(warning([paths], collected: Set(paths))?.files.map(\.fileName), ["a.mov"])
    }

    func testCountsCopiesInsideCollectedFolders() {
        let paths = ["/Users/me/Old/Project/a.mov", "/Users/me/Movies/a.mov"]
        XCTAssertEqual(warning([paths], collected: ["/Users/me/Old", "/Users/me/Movies/a.mov"])?.files.map(\.fileName), ["a.mov"])
        XCTAssertEqual(warning([paths], collected: ["/Users/me/Old", "/Users/me/Movies"])?.files.map(\.fileName), ["a.mov"])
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
        XCTAssertEqual(warning([gone, kept], collected: ["/a", "/b"])?.files.map(\.fileName), ["one.mov"])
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
