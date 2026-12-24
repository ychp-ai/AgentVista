import SwiftUI

struct DashboardLoadingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHighlighted = false

    var body: some View {
        ZStack {
            AgentVistaBackdrop()

            AgentVistaGlassGroup(spacing: 16) {
                VStack(alignment: .leading, spacing: 16) {
                    loadingOverview
                        .frame(height: DashboardWindowLayout.compactOverviewHeight)
                    loadingAnalytics
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .padding(.top, 10)
        }
        .frame(
            minWidth: DashboardWindowLayout.baseExpandedContentSize.width,
            minHeight: DashboardWindowLayout.baseExpandedContentSize.height
        )
        .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在载入本地统计")
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: true)) {
                isHighlighted = true
            }
        }
    }

    private var loadingOverview: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                DashboardLoadingBlock(width: 210, height: 20, isHighlighted: isHighlighted)
                Spacer()
                DashboardLoadingBlock(width: 90, height: 16, isHighlighted: isHighlighted)
            }
            HStack(spacing: 12) {
                ForEach(0..<5, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 8) {
                        DashboardLoadingBlock(width: 48, height: 12, isHighlighted: isHighlighted)
                        DashboardLoadingBlock(width: 78, height: 22, isHighlighted: isHighlighted)
                        DashboardLoadingBlock(width: 56, height: 10, isHighlighted: isHighlighted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .dashboardPanel(padding: 14, strong: true)
    }

    private var loadingAnalytics: some View {
        VStack(spacing: 9) {
            HStack(spacing: 2) {
                ForEach(
                    Array(["今日任务", "用量趋势", "Skills / Tools", "项目用量"].enumerated()),
                    id: \.offset
                ) { index, title in
                    Text(title)
                        .font(.system(size: 11, weight: index == 0 ? .semibold : .medium))
                        .foregroundStyle(
                            index == 0
                                ? AgentVistaTheme.dashboardPrimaryText.opacity(0.76)
                                : AgentVistaTheme.dashboardMutedText.opacity(0.7)
                        )
                        .frame(width: index == 2 ? 102 : 82, height: 24)
                        .background {
                            if index == 0 {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(AgentVistaTheme.dashboardSurfaceStrong.opacity(0.72))
                            }
                        }
                }
            }
            .padding(3)
            .background(
                AgentVistaTheme.dashboardControlBackground,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(AgentVistaTheme.dashboardBorder.opacity(0.72))
            }
            .frame(height: 30)
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "chart.xyaxis.line")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AgentVistaTheme.dashboardAccent)
                    DashboardLoadingBlock(width: 76, height: 10, isHighlighted: isHighlighted)
                    Spacer()
                    DashboardLoadingBlock(width: 108, height: 9, isHighlighted: isHighlighted)
                }

                GeometryReader { geometry in
                    VStack(spacing: 12) {
                        ForEach(0..<5, id: \.self) { index in
                            HStack(spacing: 10) {
                                DashboardLoadingBlock(
                                    width: 24,
                                    height: 8,
                                    isHighlighted: isHighlighted
                                )
                                DashboardLoadingBlock(
                                    width: max(120, geometry.size.width * loadingBarFraction(index)),
                                    height: 8,
                                    isHighlighted: isHighlighted
                                )
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                AgentVistaTheme.dashboardTile.opacity(0.72),
                in: RoundedRectangle(cornerRadius: AgentVistaTheme.cornerRadius(12), style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: AgentVistaTheme.cornerRadius(12), style: .continuous)
                    .stroke(AgentVistaTheme.dashboardBorder.opacity(0.78))
            }
        }
        .dashboardPanel(padding: 10)
    }

    private func loadingBarFraction(_ index: Int) -> CGFloat {
        [0.74, 0.52, 0.82, 0.43, 0.64][index]
    }
}

private struct DashboardLoadingMetricTile: View {
    let index: Int
    let isHighlighted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(AgentVistaTheme.dashboardControlBackground)
                    .frame(width: 26, height: 26)
                    .overlay {
                        Image(systemName: index < 2 ? "calendar" : "chart.bar.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(AgentVistaTheme.dashboardAccent.opacity(0.72))
                    }
                DashboardLoadingBlock(width: 46, height: 10, isHighlighted: isHighlighted)
                Spacer()
                DashboardLoadingBlock(width: 72, height: 16, isHighlighted: isHighlighted)
            }

            Rectangle()
                .fill(AgentVistaTheme.dashboardBorder.opacity(0.72))
                .frame(height: 1)

            HStack {
                DashboardLoadingBlock(width: 64, height: 8, isHighlighted: isHighlighted)
                Spacer()
                DashboardLoadingBlock(width: 48, height: 8, isHighlighted: isHighlighted)
            }
            HStack {
                DashboardLoadingBlock(width: 54, height: 8, isHighlighted: isHighlighted)
                Spacer()
                DashboardLoadingBlock(width: 58, height: 8, isHighlighted: isHighlighted)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            AgentVistaTheme.dashboardTile.opacity(0.74),
            in: RoundedRectangle(cornerRadius: AgentVistaTheme.cornerRadius(12), style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: AgentVistaTheme.cornerRadius(12), style: .continuous)
                .stroke(AgentVistaTheme.dashboardBorder.opacity(0.78))
        }
    }
}

private struct DashboardLoadingBlock: View {
    let width: CGFloat
    let height: CGFloat
    let isHighlighted: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: height / 2, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        AgentVistaTheme.dashboardControlBackground.opacity(0.74),
                        AgentVistaTheme.dashboardAccent.opacity(isHighlighted ? 0.16 : 0.07),
                        AgentVistaTheme.dashboardControlBackground.opacity(0.74)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(width: width, height: height)
            .opacity(isHighlighted ? 1 : 0.72)
    }
}
