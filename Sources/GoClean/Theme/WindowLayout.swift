import AppKit
import SwiftUI

/// The widths the main window's panels need, and the smallest window that holds them.
/// The views take their minimums from here, so that the window's always follows.
enum WindowLayout {
    static let sidebarWidth: ClosedRange<CGFloat> = 234...300
    static let sidebarIdealWidth: CGFloat = 258

    static let mapMinWidth: CGFloat = 420
    static let mapPadding: CGFloat = 12
    static let inspectorMinWidth: CGFloat = 330

    /// Fits a row with the widest badges, "Homebrew Formula" and "Danger", and its sizes.
    static let appListMinWidth: CGFloat = 384
    static let appDetailMinWidth: CGFloat = 360
    static let bucketPadding: CGFloat = 20

    private static let splitDivider: CGFloat = 1
    /// Keeps the Disk Map's split view off the sidebar's edge; see `DiskMapContainerView`.
    static let mapLeadingInset: CGFloat = 1

    /// What the views right of the sidebar need: the wider of the two that are split in panels.
    static let detailMinWidth = max(
        mapLeadingInset + mapPadding + mapMinWidth + mapPadding + splitDivider + inspectorMinWidth,
        bucketPadding + appListMinWidth + splitDivider + appDetailMinWidth + bucketPadding
    )

    /// Counts the sidebar at its widest, because it keeps its width when the window shrinks.
    static let windowMinSize = CGSize(width: sidebarWidth.upperBound + detailMinWidth, height: 720)

    /// `size`, made as large as the minimum where it is smaller.
    static func enlargedToMinimum(_ size: CGSize) -> CGSize {
        CGSize(width: max(size.width, windowMinSize.width), height: max(size.height, windowMinSize.height))
    }
}

extension View {
    /// Keeps the window from getting smaller than its panels need. A window that
    /// opens smaller, because an earlier version saved such a size, is enlarged.
    func keepsWindowAtMinimumSize() -> some View {
        frame(minWidth: WindowLayout.windowMinSize.width, minHeight: WindowLayout.windowMinSize.height)
            .background(WindowEnlarger())
    }
}

struct WindowEnlarger: NSViewRepresentable {
    final class EnlargingView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // The saved size is restored while the window is being set up, so look after that.
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window else { return }
                // The minimum applies to the area below the toolbar.
                let area = window.contentLayoutRect.size
                let wanted = WindowLayout.enlargedToMinimum(area)
                guard wanted != area else { return }
                let content = window.contentRect(forFrameRect: window.frame).size
                window.setContentSize(CGSize(
                    width: content.width + wanted.width - area.width,
                    height: content.height + wanted.height - area.height
                ))
            }
        }
    }

    func makeNSView(context: Context) -> EnlargingView { EnlargingView() }
    func updateNSView(_ view: EnlargingView, context: Context) {}
}
