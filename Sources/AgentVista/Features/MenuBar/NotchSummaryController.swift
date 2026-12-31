import AppKit
import SwiftUI

enum NotchSummaryLayout {
    static let height: CGFloat = 32
    static let horizontalPadding: CGFloat = 12
    static let contentSpacing: CGFloat = 8
    static let labelFontSize: CGFloat = 11

    static func label(for presentation: StatusItemPresentation, quotaDisplay: QuotaDisplayPreference) -> String {
        guard !presentation.metrics.isEmpty else { return "暂无额度" }
        let term = quotaDisplay == .remaining ? "剩余" : "已用"
        if presentation.metrics.contains(where: { $0.fraction == nil }) {
            return presentation.metrics.count == 1 ? "可用余额" : "额度与余额"
        }
        if presentation.metrics.count > 1 { return "额度\(term)" }
        switch presentation.metrics[0].window {
        case .fiveHour: return "5H 额度\(term)"
        case .weekly: return "7 天\(term)"
        case .monthly: return "月额度\(term)"
        case nil: return "额度\(term)"
        }
    }

    static func width(for presentation: StatusItemPresentation, quotaDisplay: QuotaDisplayPreference) -> CGFloat {
        let labelWidth = NSAttributedString(
            string: label(for: presentation, quotaDisplay: quotaDisplay),
            attributes: [.font: NSFont.systemFont(ofSize: labelFontSize, weight: .medium)]
        ).size().width
        return ceil(labelWidth + contentSpacing + presentation.imageSize.width + horizontalPadding * 2)
    }

    static func frame(
        screenFrame: NSRect,
        topInset: CGFloat,
        leftArea: NSRect?,
        rightArea: NSRect?,
        contentWidth: CGFloat
    ) -> NSRect? {
        guard topInset > 0,
              let leftArea, let rightArea,
              rightArea.minX > leftArea.maxX else { return nil }
        let width = min(contentWidth, screenFrame.width)
        let centerX = (leftArea.maxX + rightArea.minX) / 2
        return NSRect(
            x: min(max(centerX - width / 2, screenFrame.minX), screenFrame.maxX - width),
            y: screenFrame.maxY - topInset - height,
            width: width,
            height: height
        )
    }

    @MainActor
    static func frame(on screen: NSScreen, contentWidth: CGFloat) -> NSRect? {
        frame(
            screenFrame: screen.frame,
            topInset: screen.safeAreaInsets.top,
            leftArea: screen.auxiliaryTopLeftArea,
            rightArea: screen.auxiliaryTopRightArea,
            contentWidth: contentWidth
        )
    }
}

/// Owns only the display surface; quota values still come from StatusItemPresentation.
@MainActor
final class NotchSummaryController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<NotchSummaryView>?

    isolated deinit {
        panel?.close()
    }

    var anchorView: NSView? { hostingView }

    func hide() {
        panel?.orderOut(nil)
    }

    func update(
        frame: NSRect,
        presentation: StatusItemPresentation,
        quotaDisplay: QuotaDisplayPreference,
        theme: StatusItemTheme,
        onClick: @escaping () -> Void
    ) {
        let content = NotchSummaryView(
            presentation: presentation,
            quotaDisplay: quotaDisplay,
            theme: theme,
            onClick: onClick
        )
        if panel == nil {
            let panel = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.title = "AgentVista 刘海摘要"
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.isMovable = false
            panel.isReleasedWhenClosed = false
            panel.becomesKeyOnlyIfNeeded = true
            let hostingView = NSHostingView(rootView: content)
            panel.contentView = hostingView
            self.hostingView = hostingView
            self.panel = panel
        } else {
            hostingView?.rootView = content
        }
        panel?.setFrame(frame, display: true)
        panel?.orderFrontRegardless()
    }
}

struct NotchSummaryView: View {
    let presentation: StatusItemPresentation
    let quotaDisplay: QuotaDisplayPreference
    let theme: StatusItemTheme
    var onClick: () -> Void = {}

    var body: some View {
        Button(action: onClick) {
            HStack(spacing: NotchSummaryLayout.contentSpacing) {
                Text(NotchSummaryLayout.label(for: presentation, quotaDisplay: quotaDisplay))
                    .font(.system(size: NotchSummaryLayout.labelFontSize, weight: .medium))
                    .foregroundStyle(Color(nsColor: theme.primary))
                Image(nsImage: StatusItemRenderer(style: .notch, theme: theme).render(
                    presentation,
                    appearance: NSAppearance(named: theme.dark ? .darkAqua : .aqua)!
                ))
                .interpolation(.high)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: theme.background), in: UnevenRoundedRectangle(
                bottomLeadingRadius: theme.skin == .cyber ? 5 : 13,
                bottomTrailingRadius: theme.skin == .cyber ? 5 : 13
            ))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color(nsColor: theme.color(theme.palette.border)))
                    .frame(height: 0.5)
                    .padding(.horizontal, 13)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(
            width: NotchSummaryLayout.width(for: presentation, quotaDisplay: quotaDisplay),
            height: NotchSummaryLayout.height
        )
        .help(presentation.tooltip)
        .accessibilityLabel("AgentVista 刘海摘要")
        .accessibilityValue(presentation.label)
        .accessibilityHint("打开用量面板")
        .environment(\.colorScheme, theme.dark ? .dark : .light)
    }
}
