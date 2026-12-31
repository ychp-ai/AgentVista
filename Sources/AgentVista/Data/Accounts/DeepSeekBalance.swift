import Foundation

/// Balance is denominated in account currency. It has no reset, percentage or usage attribution.
struct DeepSeekBalance: Equatable, Sendable {
    struct Amount: Equatable, Sendable {
        let currency: String
        let total: String
        var formatted: String { (currency == "CNY" ? "¥" : "$") + total }
    }

    let amounts: [Amount]
    let isAvailable: Bool
    let observedAt: Date

    var formatted: String { amounts.map(\.formatted).joined(separator: " · ") }
    var isExhausted: Bool {
        // A positive balance in any currency is still usable. Never combine currencies.
        !amounts.isEmpty && amounts.allSatisfy { amount in
            guard let value = Decimal(string: amount.total, locale: Locale(identifier: "en_US_POSIX")) else { return false }
            return value <= 0
        }
    }

    var detail: String {
        let time = observedAt.formatted(date: .omitted, time: .shortened)
        return isAvailable ? "\(time) 查询" : "\(time) 查询 · 暂不可调用"
    }

    var expiresAt: Date { observedAt.addingTimeInterval(300) }

    func isCurrent(at date: Date) -> Bool {
        date < expiresAt
    }

    static func fetch(_ credential: AccountCredential, at date: Date) async -> Self? {
        guard credential.service == .deepSeek, let data = await AccountAPI.fetch(credential) else { return nil }
        return parse(data, at: date)
    }

    static func parse(_ data: Data, at date: Date) -> Self? {
        struct Response: Decodable {
            struct Info: Decodable {
                let currency: String
                let totalBalance: String
            }
            let isAvailable: Bool
            let balanceInfos: [Info]
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let response = try? decoder.decode(Response.self, from: data) else { return nil }
        var result: [Amount] = []
        for entry in response.balanceInfos {
            let total = entry.totalBalance
            guard ["CNY", "USD"].contains(entry.currency),
                  !result.contains(where: { $0.currency == entry.currency }),
                  total.wholeMatch(of: /-?[0-9]{1,18}(\.[0-9]{1,12})?/) != nil else { continue }
            // Preserve sub-cent precision from the API. Never add different currencies.
            let parts = total.split(separator: ".")
            var fraction = parts.count == 2 ? String(parts[1]) : ""
            while fraction.count > 2 && fraction.last == "0" { fraction.removeLast() }
            while fraction.count < 2 { fraction.append("0") }
            result.append(Amount(currency: entry.currency, total: "\(parts[0]).\(fraction)"))
        }
        guard !result.isEmpty else { return nil }
        return Self(amounts: result, isAvailable: response.isAvailable, observedAt: date)
    }
}
