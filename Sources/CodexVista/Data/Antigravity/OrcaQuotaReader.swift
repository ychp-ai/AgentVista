import Foundation

/// Reads only Orca's already-recorded, local default-account quota observations.
/// No commands, network requests, credentials, or account-specific series are used.
enum OrcaQuotaReader {
    private static let maximumFileBytes = 16 * 1_024 * 1_024

    private struct Bucket {
        let key: String
        let id: String
        let group: String
        let window: QuotaWindow
        let minutes: Int
    }

    private static let buckets: [Bucket] = [
        .init(key: "gemini-5h", id: "agy-gemini-5h", group: "Gemini", window: .fiveHour, minutes: 300),
        .init(key: "3p-5h", id: "agy-3p-5h", group: "3P", window: .fiveHour, minutes: 300),
        .init(key: "gemini-weekly", id: "agy-gemini-7d", group: "Gemini", window: .weekly, minutes: 10_080),
        .init(key: "3p-weekly", id: "agy-3p-7d", group: "3P", window: .weekly, minutes: 10_080)
    ]

    static func read(at url: URL, now: Date, calendar: Calendar) -> [QuotaSnapshot] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumFileBytes + 1),
              data.count <= maximumFileBytes,
              let document = try? JSONDecoder().decode(Document.self, from: data),
              document.version == 1 else { return [] }

        return buckets.compactMap { bucket in
            guard let series = document.series[bucket.key],
                  series.windowMinutes == bucket.minutes,
                  let point = series.points.last,
                  point.observedAt.isFinite, point.observedAt > 0,
                  point.observedAt <= now.timeIntervalSince1970,
                  point.usedPercent.isFinite, (0...100).contains(point.usedPercent),
                  let reset = point.resetsAt, reset.isFinite,
                  reset > now.timeIntervalSince1970, reset > point.observedAt,
                  reset < Double(Int64.max) / 1_000 else { return nil }

            return QuotaSnapshot(
                id: bucket.id,
                title: bucket.window == .fiveHour ? "5 小时" : "7 天",
                remaining: (100 - point.usedPercent) / 100,
                resetText: QuotaResetFormatter.string(
                    resetsAtMilliseconds: Int64(reset * 1_000), now: now, calendar: calendar
                ),
                resetsAt: Date(timeIntervalSince1970: reset),
                observedAt: Date(timeIntervalSince1970: point.observedAt),
                provider: .antigravity,
                window: bucket.window,
                group: bucket.group,
                observationSource: "Orca 默认记录（账户未确认）"
            )
        }
    }

    private struct Document: Decodable {
        let version: Int
        let series: [String: Series]

        private enum CodingKeys: String, CodingKey { case version, series }
        private struct SeriesKey: CodingKey {
            let stringValue: String
            init?(stringValue: String) { self.stringValue = stringValue }
            let intValue: Int? = nil
            init?(intValue: Int) { return nil }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            let values = try container.nestedContainer(keyedBy: SeriesKey.self, forKey: .series)
            var selected: [String: Series] = [:]
            for bucket in OrcaQuotaReader.buckets {
                guard let key = SeriesKey(stringValue: "local|antigravity|default|\(bucket.key)"),
                      let value = try? values.decode(Series.self, forKey: key) else { continue }
                selected[bucket.key] = value
            }
            series = selected
        }
    }

    private struct Series: Decodable {
        let windowMinutes: Int
        let points: [Point]
    }

    private struct Point: Decodable {
        let observedAt: Double
        let usedPercent: Double
        let resetsAt: Double?

        init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            observedAt = try values.decode(Double.self)
            usedPercent = try values.decode(Double.self)
            resetsAt = try values.decodeIfPresent(Double.self)
            guard values.isAtEnd else {
                throw DecodingError.dataCorruptedError(in: values, debugDescription: "Unexpected quota point shape")
            }
        }
    }
}
