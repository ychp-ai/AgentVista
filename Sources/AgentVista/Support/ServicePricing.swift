import Foundation

enum PricingCurrency: String, CaseIterable {
    case cny = "CNY"
    case usd = "USD"

    var title: String { self == .usd ? "美元" : "人民币" }

    func label(for value: Double, approximate: Bool) -> String {
        (approximate ? "≈" : "") + ModelCostFormatter.rate(value, symbol: self == .usd ? "$" : "¥")
    }
}

/// USD prices are also used by the local token cost estimator.
struct APIPriceRow: Identifiable, Equatable {
    let model: String
    let input: Double
    let cached: Double
    let output: Double
    let approximate: Bool

    var id: String { model }

    init(_ model: String, input: Double, cached: Double, output: Double, approximate: Bool = false) {
        self.model = model
        self.input = input
        self.cached = cached
        self.output = output
        self.approximate = approximate
    }
}

enum SubscriptionService: String, CaseIterable, Sendable {
    case codex, antigravity, glm, deepSeek

    init(provider: QuotaProvider) {
        switch provider {
        case .codex: self = .codex
        case .antigravity: self = .antigravity
        case .glm: self = .glm
        }
    }

    init(account: AccountService) {
        switch account {
        case .glm: self = .glm
        case .deepSeek: self = .deepSeek
        }
    }

    var title: String {
        switch self {
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .glm: AccountService.glm.title
        case .deepSeek: AccountService.deepSeek.title
        }
    }

    var options: [QuotaDisplayOption] {
        switch self {
        case .codex: [.codexWeekly]
        case .antigravity: [.antigravityFiveHour, .antigravityWeekly]
        case .glm: [.glmFiveHour, .glmMonthly]
        case .deepSeek: [.deepSeekBalance]
        }
    }

    var currencies: [PricingCurrency] {
        switch self {
        case .codex, .antigravity: [.usd]
        case .glm, .deepSeek: [.cny, .usd]
        }
    }

    var pricingDate: String {
        switch self {
        case .codex, .antigravity: ModelPricingCatalog.lastUpdatedDate
        case .glm, .deepSeek: "2026-12-31"
        }
    }

    var billing: String {
        switch self {
        case .codex:
            "OpenAI API 按 Token 用量单独计费。ChatGPT 订阅与 API 账单分开结算，Codex 周额度不抵扣 API 费用。"
        case .antigravity:
            "Gemini API 按模型和 Token 用量计费。这里列出付费层的文本单价，Antigravity 套餐的 5 小时和 7 天额度单独计算。"
        case .glm:
            "智谱开放平台和 Z.AI 按各自的模型单价计费。GLM Coding Plan 使用套餐额度，通用 API 调用另行计费。"
        case .deepSeek:
            "模型按 Token 用量和调用时段计费，优先扣除赠金，再扣充值余额。账户余额按原币种显示。"
        }
    }

    var pricingNote: String {
        switch self {
        case .codex:
            "推理按输出价估算。≈ 表示采用 GPT-5.5 参考价。gpt-5.6 沿用 Sol 单价。估算未计长上下文、缓存写入、加速模式和工具费用。"
        case .antigravity:
            "推理按输出价估算。未收录的 Gemini 型号参考 Gemini 4 Hydrogen，2.5 系列参考 Vertex AI。未计长上下文、缓存存储和工具费用。"
        case .glm:
            "部分模型按单次请求的输入长度分档。表中只列文本单价，缓存存储和工具调用费用另计。"
        case .deepSeek:
            "北京时间周一至周五 09:00–12:00、14:00–18:00 为高峰，中国法定节假日除外。其余时间为空闲时段。看板采用高峰美元参考价估算，不含搜索与网页抓取费。"
        }
    }

    func pricingURL(for currency: PricingCurrency) -> URL {
        let address: String = switch self {
        case .codex: "https://developers.openai.com/api/docs/pricing"
        case .antigravity: "https://ai.google.dev/gemini-api/docs/pricing"
        case .glm: currency == .cny ? "https://docs.bigmodel.cn/cn/guide/start/pricing" : "https://docs.z.ai/guides/overview/pricing"
        case .deepSeek: currency == .cny ? "https://api-docs.deepseek.com/zh-cn/quick_start/pricing/" : "https://api-docs.deepseek.com/quick_start/pricing/"
        }
        return URL(string: address)!
    }

    func prices(in currency: PricingCurrency, asOf date: Date = Date()) -> [APIPriceRow] {
        guard currencies.contains(currency) else { return [] }
        switch self {
        case .codex, .antigravity:
            return ModelPricingCatalog.listedModelIDs.compactMap { id in
                guard id.hasPrefix(self == .codex ? "gpt-" : "gemini-"),
                      let rule = ModelPricingCatalog.rule(for: id, asOf: date) else { return nil }
                return APIPriceRow(id, input: rule.inputPerMillionUSD, cached: rule.cachedInputPerMillionUSD,
                                   output: rule.outputPerMillionUSD, approximate: ModelPricingCatalog.usesReferencePricing(for: id))
            }
        case .glm:
            if currency == .cny {
                return [
                    .init("GLM-5.4", input: 8, cached: 2, output: 28),
                    .init("GLM-5.3", input: 8, cached: 2, output: 28),
                    .init("GLM-5.3-Flash", input: 0.8, cached: 0.23, output: 2.8),
                    .init("GLM-5.3-FlashX", input: 2, cached: 0.57, output: 7),
                    .init("GLM-5.3-FlashX-Legal", input: 2, cached: 0.57, output: 7),
                    .init("GLM-5.2", input: 8, cached: 2, output: 28),
                    .init("GLM-5.1 · 输入 < 32K", input: 6, cached: 1.3, output: 24),
                    .init("GLM-5.1 · 输入 ≥ 32K", input: 8, cached: 2, output: 28),
                    .init("GLM-5-Turbo · 输入 < 32K", input: 5, cached: 1.2, output: 22),
                    .init("GLM-5-Turbo · 输入 ≥ 32K", input: 7, cached: 1.8, output: 26),
                    .init("GLM-5 · 输入 < 32K", input: 4, cached: 1, output: 18),
                    .init("GLM-5 · 输入 ≥ 32K", input: 6, cached: 1.5, output: 22)
                ]
            }
            return [
                .init("GLM-5.4", input: 1.4, cached: 0.26, output: 4.4),
                .init("GLM-5.3", input: 1.4, cached: 0.26, output: 4.4),
                .init("GLM-5.3-Flash", input: 0.15, cached: 0.03, output: 0.5),
                .init("GLM-5.3-FlashX", input: 0.37, cached: 0.075, output: 1.25),
                .init("GLM-5.3-FlashX-Legal", input: 0.37, cached: 0.075, output: 1.25),
                .init("GLM-5.2", input: 1.4, cached: 0.26, output: 4.4),
                .init("GLM-5.1", input: 1.4, cached: 0.26, output: 4.4),
                .init("GLM-5", input: 1, cached: 0.2, output: 3.2),
                .init("GLM-4.7", input: 0.6, cached: 0.11, output: 2.2),
                .init("GLM-4.6", input: 0.6, cached: 0.11, output: 2.2)
            ]
        case .deepSeek:
            if currency == .cny {
                return [
                    .init("deepseek-flash · 空闲", input: 1, cached: 0.02, output: 4),
                    .init("deepseek-flash · 高峰", input: 2, cached: 0.04, output: 8),
                    .init("deepseek-v4-pro · 空闲", input: 4.5, cached: 0.15, output: 13.5),
                    .init("deepseek-v4-pro · 高峰", input: 9, cached: 0.3, output: 27)
                ]
            }
            return [
                .init("deepseek-flash · 空闲", input: 0.15, cached: 0.003, output: 0.6),
                .init("deepseek-flash · 高峰", input: 0.3, cached: 0.006, output: 1.2),
                .init("deepseek-v4-pro · 空闲", input: 0.66, cached: 0.022, output: 1.98),
                .init("deepseek-v4-pro · 高峰", input: 1.32, cached: 0.044, output: 3.96)
            ]
        }
    }
}
