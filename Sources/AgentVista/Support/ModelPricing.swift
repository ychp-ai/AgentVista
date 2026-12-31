import Foundation

struct ModelCostBreakdown: Equatable, Sendable {
    var uncachedInputUSD = 0.0
    var cachedInputUSD = 0.0
    var visibleOutputUSD = 0.0
    var reasoningUSD = 0.0

    var totalUSD: Double {
        uncachedInputUSD + cachedInputUSD + visibleOutputUSD + reasoningUSD
    }

    mutating func add(_ other: ModelCostBreakdown) {
        uncachedInputUSD += other.uncachedInputUSD
        cachedInputUSD += other.cachedInputUSD
        visibleOutputUSD += other.visibleOutputUSD
        reasoningUSD += other.reasoningUSD
    }
}

struct ModelPricingRule: Equatable, Sendable {
    let modelID: String
    let inputPerMillionUSD: Double
    let cachedInputPerMillionUSD: Double
    let outputPerMillionUSD: Double
    let longContextThresholdTokens: Int?
    let longContextInputMultiplier: Double?
    let longContextOutputMultiplier: Double?
    let cacheWriteMultiplier: Double?

    func estimate(
        uncachedInputTokens: Int64,
        cachedInputTokens: Int64,
        visibleOutputTokens: Int64,
        reasoningTokens: Int64
    ) -> Double {
        estimateBreakdown(
            uncachedInputTokens: uncachedInputTokens,
            cachedInputTokens: cachedInputTokens,
            visibleOutputTokens: visibleOutputTokens,
            reasoningTokens: reasoningTokens
        ).totalUSD
    }

    func estimateBreakdown(
        uncachedInputTokens: Int64,
        cachedInputTokens: Int64,
        visibleOutputTokens: Int64,
        reasoningTokens: Int64
    ) -> ModelCostBreakdown {
        // These are aggregate token totals, not one request's context length.
        // Apply standard rates only; request-level surcharges cannot be reconstructed.
        ModelCostBreakdown(
            uncachedInputUSD: tokenCost(uncachedInputTokens, rate: inputPerMillionUSD),
            cachedInputUSD: tokenCost(cachedInputTokens, rate: cachedInputPerMillionUSD),
            visibleOutputUSD: tokenCost(visibleOutputTokens, rate: outputPerMillionUSD),
            reasoningUSD: tokenCost(reasoningTokens, rate: outputPerMillionUSD)
        )
    }

    func tokenCost(_ tokens: Int, rate: Double) -> Double {
        tokenCost(Int64(tokens), rate: rate)
    }

    private func tokenCost(_ tokens: Int64, rate: Double) -> Double {
        Double(max(tokens, 0)) / 1_000_000 * rate
    }
}

enum ModelPricingCatalog {
    // Text-token API rates. Long-context, multimodal and other surcharges are excluded.
    // https://developers.openai.com/api/docs/models/<modelID>
    // https://ai.google.dev/gemini-api/docs/pricing
    // https://cloud.google.com/model-garden/pricing
    static let lastUpdatedDate = "2026-12-19"
    // Spark has no published API price; keep it out of publishedRules.
    static let referencePricedModelIDs = ["gpt-5.3-codex-spark"]
    static var listedModelIDs: [String] {
        publishedRules.map(\.modelID) + referencePricedModelIDs
    }

    private static let introductoryRules: [ModelPricingRule] = [
        ModelPricingRule(
            modelID: "gpt-6.3-astra",
            inputPerMillionUSD: 8,
            cachedInputPerMillionUSD: 0.4,
            outputPerMillionUSD: 40,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-6.2-astra",
            inputPerMillionUSD: 8,
            cachedInputPerMillionUSD: 0.4,
            outputPerMillionUSD: 40,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-6.2-sol",
            inputPerMillionUSD: 2,
            cachedInputPerMillionUSD: 0.1,
            outputPerMillionUSD: 10,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-6-astra",
            inputPerMillionUSD: 10,
            cachedInputPerMillionUSD: 1,
            outputPerMillionUSD: 50,
            // API metadata only; aggregate estimates intentionally use standard read rates.
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-6.1-sol",
            inputPerMillionUSD: 2,
            cachedInputPerMillionUSD: 0.1,
            outputPerMillionUSD: 10,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-6.1-terra",
            inputPerMillionUSD: 1,
            cachedInputPerMillionUSD: 0.05,
            outputPerMillionUSD: 5,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-6-sol",
            inputPerMillionUSD: 2,
            cachedInputPerMillionUSD: 0.2,
            outputPerMillionUSD: 10,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-6-luna",
            inputPerMillionUSD: 0.1,
            cachedInputPerMillionUSD: 0.01,
            outputPerMillionUSD: 0.5,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-5.6-sol",
            inputPerMillionUSD: 5,
            cachedInputPerMillionUSD: 0.5,
            outputPerMillionUSD: 30,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-5.6-terra",
            inputPerMillionUSD: 2,
            cachedInputPerMillionUSD: 0.2,
            outputPerMillionUSD: 12,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-5.6-luna",
            inputPerMillionUSD: 0.2,
            cachedInputPerMillionUSD: 0.02,
            outputPerMillionUSD: 1.2,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: 1.25
        ),
        ModelPricingRule(
            modelID: "gpt-5.5",
            inputPerMillionUSD: 5,
            cachedInputPerMillionUSD: 0.5,
            outputPerMillionUSD: 30,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: nil
        ),
        ModelPricingRule(
            modelID: "gpt-5.4",
            inputPerMillionUSD: 2.5,
            cachedInputPerMillionUSD: 0.25,
            outputPerMillionUSD: 15,
            longContextThresholdTokens: 272_000,
            longContextInputMultiplier: 2,
            longContextOutputMultiplier: 1.5,
            cacheWriteMultiplier: nil
        ),
        ModelPricingRule(
            modelID: "gpt-5.4-mini",
            inputPerMillionUSD: 0.75,
            cachedInputPerMillionUSD: 0.075,
            outputPerMillionUSD: 4.5,
            longContextThresholdTokens: nil,
            longContextInputMultiplier: nil,
            longContextOutputMultiplier: nil,
            cacheWriteMultiplier: nil
        ),
        textRule("gemini-4-carbon", input: 4, cached: 0.20, output: 20),
        textRule("gemini-4-neon", input: 3, cached: 0.15, output: 15),
        textRule("gemini-4-hydrogen", input: 1.5, cached: 0.075, output: 7.5),
        // Gemini Developer API rate as published on 2026-12-19, including the
        // temporary rate through 2026-12-31. The catalog re-prices historical totals.
        textRule("gemini-3.8-flash", input: 0.75, cached: 0.075, output: 3.75),
        textRule("gemini-3.1-pro-preview", input: 2, cached: 0.20, output: 12),
        textRule("gemini-3.1-flash-lite", input: 0.25, cached: 0.025, output: 1.5),
        textRule("gemini-3-flash-preview", input: 0.5, cached: 0.05, output: 3),
        // Vertex AI published text rates for legacy 2.5 models.
        textRule("gemini-2.5-pro", input: 1.25, cached: 0.125, output: 10),
        textRule("gemini-2.5-flash", input: 0.30, cached: 0.03, output: 2.5),
        textRule("gemini-2.5-flash-lite", input: 0.10, cached: 0.01, output: 0.40)
    ]

    private static let regularRules: [ModelPricingRule] = introductoryRules.map { rule in
        rule.modelID == "gemini-3.8-flash"
            ? textRule("gemini-3.8-flash", input: 1.5, cached: 0.15, output: 7.5)
            : rule
    }
    private static let gemini38PriceChange = Date(timeIntervalSince1970: 1_798_761_600) // 2027-01-01 UTC

    // Dashboard totals are aggregated across billing periods, so use the peak
    // USD rate as a labelled reference for DeepSeek, never as an account charge.
    private static let localModelRules: [ModelPricingRule] = {
        let rows = SubscriptionService.glm.prices(in: .usd)
            + SubscriptionService.deepSeek.prices(in: .usd).filter { $0.model.hasSuffix(" · 高峰") }
        return rows.map { row in
            let id = row.model.components(separatedBy: " · ")[0].lowercased()
            return textRule(id, input: row.input, cached: row.cached, output: row.output)
        }
    }()

    static var publishedRules: [ModelPricingRule] { rules(asOf: Date()) }

    static func rule(for modelID: String, asOf: Date = Date()) -> ModelPricingRule? {
        let rules = rules(asOf: asOf)
        return explicitRule(for: modelID, in: rules)
            ?? rules.first { $0.modelID == (normalized(modelID).hasPrefix("gemini-") ? "gemini-4-hydrogen" : "gpt-5.5") }
    }

    static func usesReferencePricing(for modelID: String) -> Bool {
        let id = normalized(modelID)
        if id.hasPrefix("deepseek-") { return true }
        return explicitRule(for: modelID, in: introductoryRules) == nil
    }

    private static func rules(asOf date: Date) -> [ModelPricingRule] {
        date < gemini38PriceChange ? introductoryRules : regularRules
    }

    private static func explicitRule(for modelID: String, in rules: [ModelPricingRule]) -> ModelPricingRule? {
        let lowercasedID = normalized(modelID)
        var normalizedID = lowercasedID == "gpt-5.6"
            ? "gpt-5.6-sol"
            : lowercasedID
        if normalizedID.hasPrefix("gemini-") {
            for suffix in ["-low", "-medium", "-high"] where normalizedID.hasSuffix(suffix) {
                normalizedID.removeLast(suffix.count)
                break
            }
        }
        if normalizedID.hasPrefix("glm-") || normalizedID.hasPrefix("deepseek-") {
            return localModelRules.first { $0.modelID == normalizedID }
        }
        return rules.first { $0.modelID == normalizedID }
    }

    private static func normalized(_ modelID: String) -> String {
        modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func textRule(_ id: String, input: Double, cached: Double, output: Double) -> ModelPricingRule {
        ModelPricingRule(modelID: id, inputPerMillionUSD: input, cachedInputPerMillionUSD: cached,
                         outputPerMillionUSD: output, longContextThresholdTokens: nil,
                         longContextInputMultiplier: nil, longContextOutputMultiplier: nil,
                         cacheWriteMultiplier: nil)
    }
}

enum ModelCostFormatter {
    static func usd(_ value: Double, approximate: Bool = false) -> String {
        guard value.isFinite, value >= 0 else { return "—" }
        let formatted: String
        if value >= 1 {
            formatted = String(format: "$%.2f", value)
        } else if value >= 0.01 {
            formatted = String(format: "$%.3f", value)
        } else {
            formatted = String(format: "$%.4f", value)
        }
        return approximate ? "≈" + formatted : formatted
    }

    static func rate(_ value: Double, symbol: String = "$") -> String {
        let formatted = symbol + String(format: "%.3f", value)
        return formatted.hasSuffix("0") ? String(formatted.dropLast()) : formatted
    }
}
