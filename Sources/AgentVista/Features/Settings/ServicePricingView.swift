import SwiftUI

struct ServicePricingButton: View {
    let service: SubscriptionService
    @State private var isPresented = false

    var body: some View {
        Button("API 计费", systemImage: "doc.text.magnifyingglass") { isPresented.toggle() }
            .buttonStyle(.borderedProminent)
            .tint(AgentVistaTheme.dashboardAccent)
            .font(.callout.weight(.medium))
            .fixedSize()
            .accessibilityLabel("\(service.title) API 计费与模型费用")
            .help("查看 \(service.title) 的 API 计费方式和模型单价")
            .popover(isPresented: $isPresented) {
                ModelPricingExplanationView(service: service)
            }
    }
}

struct ModelPricingExplanationView: View {
    let service: SubscriptionService
    let isExpanded: Bool
    @State private var currency: PricingCurrency

    init(service: SubscriptionService, currency: PricingCurrency? = nil, isExpanded: Bool = false) {
        self.service = service
        self.isExpanded = isExpanded
        _currency = State(initialValue: currency ?? service.currencies[0])
    }

    var body: some View {
        let rows = service.prices(in: currency)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                SubscriptionServiceIcon(service: service)
                Text("\(service.title) · API 计费").font(.headline)
                Spacer()
                if !isExpanded {
                    Button("在窗口中查看", systemImage: "arrow.up.right.square") {
                        DetailReadingWindowController.shared.show(title: "\(service.title) · API 计费与模型费用") {
                            AgentVistaScrollView {
                                ModelPricingExplanationView(service: service, currency: currency, isExpanded: true)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(AgentVistaTheme.dashboardAccent)
                    .font(.caption)
                }
            }

            Text(service.billing)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Text("模型费用").font(.body.weight(.semibold))
                Text("每 100 万 Token · \(currency.title)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if service.currencies.count > 1 {
                    Picker("价格区域与币种", selection: $currency) {
                        ForEach(service.currencies, id: \.self) { option in
                            Text(currencyLabel(option)).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            VStack(spacing: 0) {
                tableLine("模型", input: "未缓存输入", cached: "缓存输入", output: "输出")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Divider()
                if isExpanded {
                    priceRows(rows)
                } else {
                    AgentVistaScrollView {
                        priceRows(rows)
                    }
                    .id(currency)
                    .frame(height: CGFloat(min(rows.count, 8)) * 32)
                }
            }
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text(service.pricingNote)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 14) {
                Link("官方定价 ↗", destination: service.pricingURL(for: currency))
                if service == .codex {
                    Link("模型对比 ↗", destination: URL(string: "https://developers.openai.com/api/docs/models/compare")!)
                }
                Spacer()
                Text("价格更新于 \(service.pricingDate)").foregroundStyle(.secondary)
            }
            .font(.caption)
        }
        .padding(16)
        .frame(minWidth: 510, maxWidth: isExpanded ? .infinity : 510, alignment: .leading)
        .background(AgentVistaVisualEffect(style: .popover))
    }

    private func currencyLabel(_ option: PricingCurrency) -> String {
        if service == .glm { return option == .cny ? "国内 · 人民币" : "全球 · 美元" }
        return option.title
    }

    private func priceRows(_ rows: [APIPriceRow]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                tableLine(
                    row.model,
                    input: currency.label(for: row.input, approximate: row.approximate),
                    cached: currency.label(for: row.cached, approximate: row.approximate),
                    output: currency.label(for: row.output, approximate: row.approximate)
                )
                .font(.callout.monospacedDigit())
                .overlay(alignment: .bottom) {
                    if row.id != rows.last?.id { Divider() }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func tableLine(_ model: String, input: String, cached: String, output: String) -> some View {
        HStack(spacing: 8) {
            Text(model).frame(maxWidth: .infinity, alignment: .leading)
            Text(input).frame(width: 76, alignment: .trailing)
            Text(cached).frame(width: 70, alignment: .trailing)
            Text(output).frame(width: 70, alignment: .trailing)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .padding(.horizontal, 12)
        .frame(height: 32)
    }
}
