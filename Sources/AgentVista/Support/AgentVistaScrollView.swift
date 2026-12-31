import SwiftUI

/// The viewport is expressed in the content's coordinate space. Ignore leading
/// bounce and fractional layout rounding when the entire content already fits.
enum ScrollHint {
    static func hasMore(content: CGSize, viewport: CGRect, axis: Axis) -> Bool {
        guard !viewport.isEmpty else { return false }
        switch axis {
        case .vertical: return content.height - max(viewport.height, viewport.maxY) > 0.5
        case .horizontal: return content.width - max(viewport.width, viewport.maxX) > 0.5
        }
    }
}

struct AgentVistaScrollView<Content: View>: View {
    private let axis: Axis
    private let showsIndicators: Bool
    private let content: Content
    @State private var hasMore = false

    init(_ axis: Axis = .vertical, showsIndicators: Bool = true, @ViewBuilder content: () -> Content) {
        self.axis = axis
        self.showsIndicators = showsIndicators
        self.content = content()
    }

    var body: some View {
        ScrollView(axis == .vertical ? .vertical : .horizontal, showsIndicators: showsIndicators) {
            content.onGeometryChange(for: Bool.self) { [axis] geometry in
                guard let viewport = geometry.bounds(of: .scrollView(axis: axis)) else { return false }
                return ScrollHint.hasMore(content: geometry.size, viewport: viewport, axis: axis)
            } action: { remaining in
                hasMore = remaining
            }
        }
        .overlay(alignment: axis == .vertical ? .bottom : .trailing) {
            if hasMore {
                hint
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
    }

    private var hint: some View {
        let vertical = axis == .vertical
        return Image(systemName: vertical ? "chevron.compact.down" : "chevron.compact.right")
            .font(.system(size: 18, weight: .bold))
            .foregroundStyle(AgentVistaTheme.dashboardAccent)
            .frame(width: vertical ? 34 : 16, height: vertical ? 16 : 28)
            .background(AgentVistaTheme.dashboardSurfaceStrong, in: Capsule())
            .overlay { Capsule().stroke(AgentVistaTheme.dashboardAccent.opacity(0.3), lineWidth: 0.75) }
            .shadow(color: .black.opacity(0.14), radius: 2, y: 1)
            .padding(vertical ? .bottom : .trailing, 4)
            .accessibilityLabel(vertical ? "向下滚动查看更多" : "向右滚动查看更多")
    }
}
