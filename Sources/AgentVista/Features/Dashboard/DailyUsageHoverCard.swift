import SwiftUI

struct DailyUsageHoverCard: View {
    let usage: DailyUsage
    let dateText: String
    @Binding var showsModelDetails: Bool
    var isExpanded = false
    var showsCodexQuota = true
    @State private var showsQuotaChanges = false

    var body: some View {
        // Keep the native popover size stable. Content-driven resizing enters
        // AppKit's animated window layout, which can crash during disclosure updates.
        AgentVistaScrollView(.vertical) {
            cardContent
        }
        .scrollIndicators(.visible)
        .frame(width: isExpanded ? nil : 308, height: isExpanded ? nil : 400)
        .background(
            AgentVistaTheme.dashboardSurface,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(AgentVistaTheme.dashboardBorder)
        }
        .shadow(color: AgentVistaTheme.dashboardShadow, radius: 7, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            "\(dateText)，总 Token \(usage.total)\(quotaAccessibilityDescription)，输入 \(usage.uncachedInput)（\(tokenShare(usage.uncachedInput))），缓存 \(usage.cachedInput)（\(tokenShare(usage.cachedInput))），输出 \(usage.output)（\(tokenShare(usage.output))），推理 \(usage.reasoning)（\(tokenShare(usage.reasoning))）\(costAccessibilityDescription)"
        )
    }

    private var quotaAccessibilityDescription: String {
        showsCodexQuota ? "，Codex 额度消耗 \(usage.quotaConsumption.formatted)" : ""
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(dateText)
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                Spacer(minLength: 0)
                if !isExpanded {
                    Button("完整明细", systemImage: "arrow.up.right.square") {
                        DetailReadingWindowController.shared.show(title: "\(dateText) · 用量明细") {
                            DailyUsageHoverCard(usage: usage, dateText: dateText,
                                               showsModelDetails: .constant(true), isExpanded: true,
                                               showsCodexQuota: showsCodexQuota)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(AgentVistaTheme.dashboardAccent)
                    .help("在独立窗口查看完整用量与模型明细")
                }
            }
            .font(.system(size: 11, weight: .medium))

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(TokenFormatter.compact(usage.total))
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .foregroundStyle(AgentVistaTheme.dashboardPrimaryText)
                    .monospacedDigit()
                    .help(usage.total.formatted())
                Text("总 Token")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                Spacer(minLength: 8)
                if showsCodexQuota {
                    Text("Codex 额度消耗")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                    Text(usage.quotaConsumption.formatted)
                        .font(AgentVistaTheme.metricFont(size: 15))
                        .foregroundStyle(AgentVistaTheme.dashboardAccent)
                        .monospacedDigit()
                        .help(QuotaConsumption.help)
                }
            }
            .padding(.bottom, 5)

            Rectangle()
                .fill(AgentVistaTheme.dashboardBorder.opacity(0.8))
                .frame(height: 1)

            TokenCompositionView(
                breakdown: TokenBreakdown(input: usage.uncachedInput, cachedInput: usage.cachedInput,
                                          output: usage.output, reasoning: usage.reasoning),
                total: usage.total, compact: true
            )
            .padding(.vertical, 5)

            if showsCodexQuota, let statistics = usage.quotaStatistics {
                Divider()
                HStack {
                    Text("7 天额度 · 平均每 1%")
                    Spacer()
                    Text(statistics.tokensPerPercent.map {
                        "≈ " + $0.formatted(.number.precision(.fractionLength(0))) + " Token"
                    } ?? "样本不足")
                    .foregroundStyle(AgentVistaTheme.dashboardAccent)
                }
                .font(.system(size: 10, weight: .medium))
                Text("按同日、同周期的观测区间估算；仅含本机 Token。")
                    .font(.system(size: 11))
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                if statistics.tokensPerPercent != nil {
                    Text("有效样本消耗 \(statistics.consumedPercentagePoints.formatted(.number.precision(.fractionLength(2)))) 个百分点")
                        .font(.system(size: 11))
                        .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                }
                Button {
                    showsQuotaChanges.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showsQuotaChanges ? "chevron.down" : "chevron.right")
                            .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                            .accessibilityHidden(true)
                        Text("额度变动记录 · 本地时间（\(statistics.changes.count)）")
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 10))
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showsQuotaChanges ? "已展开" : "已折叠")
                if showsQuotaChanges {
                    VStack(alignment: .leading, spacing: 6) {
                        if statistics.changes.isEmpty {
                            Text("暂无额度变动观测")
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(statistics.changes.reversed()) { change in
                                    HStack {
                                        Text(change.observedAt.formatted(Date.FormatStyle(timeZone: .autoupdatingCurrent).month(.twoDigits).day(.twoDigits).hour().minute().second()))
                                        Text(change.reason)
                                        Spacer(minLength: 4)
                                        Text("剩余 " + TokenFormatter.percentage(change.remaining))
                                    }
                                }
                            }
                        }
                    }
                    .font(.system(size: 10))
                }
            }

            if let estimatedCostUSD = usage.estimatedCostUSD {
                Rectangle()
                    .fill(AgentVistaTheme.dashboardBorder.opacity(0.8))
                    .frame(height: 1)

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("API 等值预计花费")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AgentVistaTheme.dashboardMutedText)

                    Spacer(minLength: 8)

                    Text(ModelCostFormatter.usd(
                        estimatedCostUSD,
                        approximate: usage.referencePricedModelCount > 0
                    ))
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(AgentVistaTheme.dashboardAccent)
                        .monospacedDigit()
                }

                if usage.unpricedModelCount > 0 {
                    Text("部分估算 · \(usage.unpricedModelCount) 个模型未定价")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                } else if usage.referencePricedModelCount > 0 {
                    Text("参考估算 · \(usage.referencePricedModelCount) 个模型使用参考单价")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                }
            }
            if !usage.modelEntries.isEmpty {
                Divider()
                if isExpanded {
                    Text("模型明细 · \(usage.modelEntries.count) 个模型")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.vertical, 6)
                } else {
                    Button {
                        showsModelDetails.toggle()
                    } label: {
                        HStack {
                            Text(showsModelDetails ? "收起模型明细" : "查看模型明细")
                            Spacer()
                            Text("\(usage.modelEntries.count) 个模型")
                                .foregroundStyle(AgentVistaTheme.dashboardMutedText)
                            Image(systemName: showsModelDetails ? "chevron.up" : "chevron.down")
                        }
                        .font(.system(size: 11, weight: .medium))
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(AgentVistaTheme.dashboardAccent)
                    .accessibilityValue(showsModelDetails ? "已展开" : "已折叠")
                }
                if isExpanded || showsModelDetails {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(usage.modelEntries) { entry in
                            modelSection(entry)
                        }
                    }
                    .padding(.vertical, 5)
                }
                Text("API 等值估算，不代表订阅实际账单。")
                    .font(.system(size: 11))
                    .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            }
        }
        .frame(width: isExpanded ? nil : 290)
        .frame(maxWidth: isExpanded ? .infinity : nil, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
    }

    private func modelSection(_ entry: ModelUsageEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.model)
                    .font(.system(size: 10, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Text(TokenFormatter.compact(entry.totalTokens))
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
            }
            TokenCompositionView(
                breakdown: TokenBreakdown(
                    input: entry.uncachedInputTokens, cachedInput: entry.cachedInputTokens,
                    output: entry.visibleOutputTokens, reasoning: entry.reasoningTokens
                ),
                total: entry.totalTokens, compact: true
            )
            HStack {
                Text("API 等值预计花费")
                Spacer()
                Text(entry.estimatedCostUSD.map {
                    ModelCostFormatter.usd($0, approximate: ModelPricingCatalog.usesReferencePricing(for: entry.model))
                } ?? "未定价")
                    .foregroundStyle(AgentVistaTheme.dashboardAccent)
                    .monospacedDigit()
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(AgentVistaTheme.dashboardMutedText)
            Divider()
        }
    }

    private var costAccessibilityDescription: String {
        guard let estimatedCostUSD = usage.estimatedCostUSD else { return "" }
        let unpricedDescription = usage.unpricedModelCount > 0
            ? "，\(usage.unpricedModelCount) 个模型未定价"
            : ""
        let referenceDescription = usage.referencePricedModelCount > 0
            ? "，\(usage.referencePricedModelCount) 个模型采用参考单价"
            : ""
        let cost = ModelCostFormatter.usd(
            estimatedCostUSD,
            approximate: usage.referencePricedModelCount > 0
        )
        return "，API 等值预计花费 \(cost)\(unpricedDescription)\(referenceDescription)"
    }

    private func tokenShare(_ value: Int) -> String {
        TokenFormatter.percentage(usage.total > 0 ? Double(value) / Double(usage.total) : 0)
    }

}
