import AppKit
@testable import GoClean
import GoCleanCore
import SwiftUI
import XCTest

/// Shrinks the main window to its minimum in every view, and checks that its panels stay inside.
@MainActor
final class WindowLayoutTests: XCTestCase {
    /// Set on the build machine, where the window may be shown and is saved as a picture.
    private let artifacts = ProcessInfo.processInfo.environment["CI_ARTIFACTS"]
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoCleanWindowTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    func testMinimumFitsA13InchMacBook() {
        // 1440 x 900 is the default scaling; the menu bar, toolbar and Dock take about 160 points.
        XCTAssertLessThanOrEqual(WindowLayout.windowMinSize.width, 1440)
        XCTAssertLessThanOrEqual(WindowLayout.windowMinSize.height, 900 - 160)
        // The map keeps the most room of the three panels.
        XCTAssertGreaterThan(WindowLayout.mapMinWidth, WindowLayout.inspectorMinWidth)
        XCTAssertGreaterThan(WindowLayout.mapMinWidth, WindowLayout.sidebarWidth.upperBound)
    }

    func testPanelsStayInsideTheSmallestWindow() async throws {
        let viewModel = try await sampleViewModel()
        let window = makeWindow(viewModel, size: CGSize(width: 1600, height: 1000))
        defer { window.close() }

        for section in SidebarSection.allCases {
            for mode in section == .diskMap ? DiskMapViewMode.allCases : [.orbital] {
                let name = section == .diskMap ? "\(section)-\(mode)" : "\(section)"
                viewModel.selectedSection = section
                viewModel.diskMapMode = mode
                window.setContentSize(CGSize(width: 1600, height: 1000))
                await settle(window)
                // The widest sidebar and list, which is what a smaller window has to take back.
                let views = splitViews(in: window)
                for split in views where split.arrangedSubviews.count == 2 {
                    split.setPosition(split === views.first ? 300 : split.bounds.width - 480, ofDividerAt: 0)
                }
                await settle(window)
                for width in stride(from: 1550, to: WindowLayout.windowMinSize.width, by: -50) {
                    window.setContentSize(CGSize(width: width, height: 800))
                    window.layoutIfNeeded()
                }
                window.setContentSize(WindowLayout.windowMinSize)
                await settle(window)

                let content = try XCTUnwrap(window.contentView)
                // Asked for the minimum without the toolbar's height, the window stops where it fits both.
                XCTAssertEqual(window.contentLayoutRect.size, WindowLayout.windowMinSize, name)
                for split in splitViews(in: window) {
                    let frames = split.arrangedSubviews.map { $0.convert($0.bounds, to: content) }
                    for frame in frames {
                        XCTAssertGreaterThanOrEqual(frame.minX, -0.5, "\(name): \(frames)")
                        XCTAssertLessThanOrEqual(frame.maxX, content.bounds.maxX + 0.5, "\(name): \(frames)")
                    }
                }
                try savePicture(of: window, name: name)
            }
        }
    }

    func testLastCopyWarningFitsTheSmallestWindow() async throws {
        let viewModel = try await sampleViewModel()
        viewModel.stagedItems += viewModel.duplicateGroups[0].files.map { $0.asCleanupItem() }
        XCTAssertNotNil(viewModel.lastCopyWarning)
        let window = makeWindow(viewModel, size: WindowLayout.windowMinSize)
        defer { window.close() }
        for section in SidebarSection.allCases {
            viewModel.selectedSection = section
            await settle(window)
            window.setContentSize(WindowLayout.windowMinSize)
            await settle(window)
            XCTAssertEqual(window.contentLayoutRect.size, WindowLayout.windowMinSize, "\(section)")
            if section == .duplicates || section == .diskMap {
                try savePicture(of: window, name: "last-copy-\(section)")
            }
        }
    }

    func testWindowRestoredTooSmallIsEnlarged() async throws {
        let window = makeWindow(AppViewModel(), size: CGSize(width: 700, height: 400))
        defer { window.close() }
        await settle(window)
        XCTAssertEqual(window.contentLayoutRect.size, WindowLayout.windowMinSize)
    }

    /// A window with no minimum of its own, so that only the enlarging view can change its size.
    func testEnlargerOnlyTouchesWindowsThatAreTooSmall() async throws {
        let minimum = WindowLayout.windowMinSize
        for (size, expected) in [
            (CGSize(width: 700, height: 400), minimum),
            (CGSize(width: 1300, height: 400), CGSize(width: 1300, height: minimum.height)),
            (CGSize(width: 1300, height: 800), CGSize(width: 1300, height: 800))
        ] {
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(WindowEnlarger.EnlargingView())
            await settle(window)
            XCTAssertEqual(window.contentLayoutRect.size, expected, "opened at \(size)")
            window.close()
        }
    }

    // MARK: - Helpers

    private func makeWindow(_ viewModel: AppViewModel, size: CGSize) -> NSWindow {
        let host = NSHostingController(rootView: MainSplitView(viewModel: viewModel).keepsWindowAtMinimumSize())
        host.sizingOptions = [.minSize]
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.setContentSize(size)
        if artifacts != nil {
            NSApplication.shared.setActivationPolicy(.regular)
            window.orderFrontRegardless()
        }
        return window
    }

    private func settle(_ window: NSWindow) async {
        for _ in 0..<6 {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    private func splitViews(in window: NSWindow) -> [NSSplitView] {
        func search(_ view: NSView) -> [NSSplitView] {
            ((view as? NSSplitView).map { [$0] } ?? []) + view.subviews.flatMap(search)
        }
        return window.contentView.map(search) ?? []
    }

    private func savePicture(of window: NSWindow, name: String) throws {
        guard let artifacts else { return }
        let file = URL(fileURLWithPath: artifacts).appendingPathComponent("window-\(name).png")
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l\(window.windowNumber)", file.path]
        try capture.run()
        capture.waitUntilExit()
        if capture.terminationStatus == 0, FileManager.default.fileExists(atPath: file.path) { return }
        // Without permission to record the screen, the window can still draw itself.
        let content = try XCTUnwrap(window.contentView)
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: file)
    }

    /// Results in every view, with names and paths long enough to need shortening.
    private func sampleViewModel() async throws -> AppViewModel {
        func item(_ name: String, _ bucket: CleanupBucketKind, tag: String? = nil) -> CleanupItem {
            CleanupItem(
                url: URL(fileURLWithPath: "/Users/sample/Library/Application Support/A Rather Long Folder Name/\(name)"),
                size: 123_456_789_012, bucket: bucket, confidence: .high,
                rationale: "A reason that is long enough to need shortening when the window is small.",
                lastModified: Date(timeIntervalSince1970: 1_700_000_000), tag: tag, isDirectory: true
            )
        }
        let viewModel = AppViewModel()
        let bundleID = "com.averylongvendorname.averylongproductname.desktop"
        viewModel.orphanGroups = [
            OrphanAppGroup(id: "a", appName: "An App With a Long Name", bundleHint: bundleID, status: .likelyOrphaned,
                           rationale: "No installed app has the bundle ID '\(bundleID)'.", items: [item("orphan", .orphanedAppData)]),
            OrphanAppGroup(id: "b", appName: "Something", bundleHint: nil, status: .unknown,
                           rationale: "No installed app matches 'Something'.", items: [item("unknown", .orphanedAppData)])
        ]
        viewModel.hasScannedOrphans = true
        viewModel.devCacheItems = [DevCacheCategory.appCaches, .rustGoJvmPython].map { item("cache \($0)", .devAndAppCaches, tag: $0.rawValue) }
        for name in [".gradle", ".cocoapods", ".something-with-a-rather-long-name"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("Home/\(name)"), withIntermediateDirectories: true)
        }
        viewModel.homeDotfolders = await HomeDotfolderAnalyzer(
            homeDirectory: folder.appendingPathComponent("Home"),
            softwareSources: .init(applicationDirectories: []),
            toolLocations: .init(commandDirectories: [])
        ).analyze()
        XCTAssertEqual(viewModel.homeDotfolders.count, 3)
        viewModel.hasScannedDevCaches = true
        viewModel.dumpJunkItems = DumpJunkCategory.allCases.map { item("dump \($0)", .dumpAndJunk, tag: $0.rawValue) }
        viewModel.hasScannedDumps = true
        viewModel.largeMediaItems = [item("video.mov", .largeMedia, tag: LargeMediaKind.video.rawValue)]
        viewModel.hasScannedLargeMedia = true
        viewModel.duplicateGroups = [DuplicateGroup(sha256: "abc123", fileSize: 5_000_000_000, files: ["one.mov", "two.mov"].map {
            DuplicateFileEntry(url: URL(fileURLWithPath: "/Users/sample/Movies/A Long Folder/\($0)"),
                               size: 5_000_000_000, modificationDate: nil, creationDate: nil)
        })]
        viewModel.hasScannedDuplicates = true
        viewModel.installedApps = [
            InstalledApplication(
                id: "sample", name: "An App With a Long Name", bundleIdentifier: bundleID, version: "12.34.5678",
                source: .directDownload, installPath: URL(fileURLWithPath: "/Applications/An App With a Long Name.app"),
                appSize: 12_345_678_901, associatedFiles: [item("left over", .applications)]
            ),
            InstalledApplication(
                id: "formula", name: "a-formula-with-a-long-name", version: "2026.12.27_1",
                source: .homebrewFormula, installPath: URL(fileURLWithPath: "/opt/homebrew/Cellar/a-formula-with-a-long-name"),
                appSize: 123_456_789, associatedFiles: [item("formula data", .applications)],
                reverseDependencies: ["another-formula"]
            )
        ]
        viewModel.hasScannedApps = true
        viewModel.stagedItems = [item("orphan", .orphanedAppData)]

        let root = folder.appendingPathComponent("A Folder With a Rather Long Name")
        for i in 1...12 {
            let child = root.appendingPathComponent("folder number \(i) with a long name")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 40_000 * i).write(to: child.appendingPathComponent("file.bin"))
        }
        viewModel.startDiskScan(url: root)
        for _ in 0..<200 where viewModel.isScanningDisk || viewModel.rootNode == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(viewModel.rootNode)
        viewModel.skippedMounts = [SkippedMount(path: "/Users/sample/Pictures/photo-backup", kind: .network, fsType: "smbfs")]
        return viewModel
    }
}
