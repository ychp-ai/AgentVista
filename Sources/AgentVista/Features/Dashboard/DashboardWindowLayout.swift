import AppKit
import SwiftUI

enum DashboardWindowLayout {
    static let compactOverviewHeight: CGFloat = 140
    static let standardOverviewHeight: CGFloat = 310
    static let subscriptionOverviewHeight: CGFloat = 310
    static let baseExpandedContentSize = CGSize(width: 920, height: 690)

    static func overviewHeight(hasSubscriptionCycle: Bool) -> CGFloat {
        hasSubscriptionCycle ? subscriptionOverviewHeight : standardOverviewHeight
    }

    static func expandedContentSize(hasSubscriptionCycle: Bool) -> CGSize {
        let additionalHeight = overviewHeight(hasSubscriptionCycle: hasSubscriptionCycle)
            - standardOverviewHeight
        return CGSize(
            width: baseExpandedContentSize.width,
            height: baseExpandedContentSize.height + additionalHeight
        )
    }

    static func targetExpandedContentSize(current: CGSize, requested: CGSize) -> CGSize {
        CGSize(width: max(current.width, requested.width), height: max(current.height, requested.height))
    }

    /// NSWindow content size can include the transparent toolbar; dashboard size cannot.
    static func windowContentSize(for usableSize: CGSize, contentSize: CGSize, layoutSize: CGSize) -> CGSize {
        CGSize(
            width: usableSize.width + max(0, contentSize.width - layoutSize.width),
            height: usableSize.height + max(0, contentSize.height - layoutSize.height)
        )
    }
}

struct DashboardWindowSizingBridge: NSViewRepresentable {
    let expandedContentSize: CGSize

    func makeNSView(context: Context) -> DashboardWindowSizingView {
        let view = DashboardWindowSizingView()
        view.setLayout(expandedContentSize: expandedContentSize)
        return view
    }

    func updateNSView(_ nsView: DashboardWindowSizingView, context: Context) {
        nsView.setLayout(expandedContentSize: expandedContentSize)
    }
}

struct DashboardWindowChromeBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> DashboardWindowChromeView {
        DashboardWindowChromeView()
    }

    func updateNSView(_ nsView: DashboardWindowChromeView, context: Context) {
        nsView.hideWindowTitle()
    }
}

@MainActor
final class DashboardWindowChromeView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hideWindowTitle()
    }

    func hideWindowTitle() {
        window?.titleVisibility = .hidden
    }
}

@MainActor
final class DashboardWindowSizingView: NSView {
    private var requestedExpandedContentSize = DashboardWindowLayout.baseExpandedContentSize
    private weak var managedWindow: NSWindow?
    private var layoutObservation: NSKeyValueObservation?
    private var sizingUpdatePending = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard managedWindow !== window else { return }
        layoutObservation = nil
        managedWindow = window
        // SwiftUI may install or rebuild its toolbar after this view joins the window.
        layoutObservation = window?.observe(\.contentLayoutRect, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.scheduleSizingUpdate() }
        }
        scheduleSizingUpdate()
    }

    func setLayout(expandedContentSize: CGSize) {
        guard requestedExpandedContentSize != expandedContentSize else { return }
        requestedExpandedContentSize = expandedContentSize
        scheduleSizingUpdate()
    }

    private func scheduleSizingUpdate() {
        guard !sizingUpdatePending else { return }
        sizingUpdatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sizingUpdatePending = false
            self.applyRequestedState()
        }
    }

    private func applyRequestedState() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let layoutSize = window.contentLayoutRect.size
        guard layoutSize.width > 0, layoutSize.height > 0 else { return }
        var frame = window.frame
        let contentSize = window.contentRect(forFrameRect: frame).size
        let minimumContentSize = DashboardWindowLayout.windowContentSize(
            for: requestedExpandedContentSize, contentSize: contentSize, layoutSize: layoutSize
        )
        if window.contentMinSize != minimumContentSize {
            window.contentMinSize = minimumContentSize
        }
        let targetSize = DashboardWindowLayout.targetExpandedContentSize(
            current: layoutSize, requested: requestedExpandedContentSize
        )
        guard targetSize.width - layoutSize.width > 0.5 || targetSize.height - layoutSize.height > 0.5 else { return }

        let heightIncrease = targetSize.height - layoutSize.height
        frame.size.width += targetSize.width - layoutSize.width
        frame.size.height += heightIncrease
        frame.origin.y -= heightIncrease
        // Immediate sizing avoids overlapping animated resizes during loading/skin changes.
        window.setFrame(frame, display: true, animate: false)
    }
}
