import CoreFoundation
import Darwin
import Foundation

// The bounded posix_spawn/poll approach is adapted from codexU's
// AntigravityQuotaReader (https://github.com/shanggqm/codexU), MIT License.
// Copyright (c) 2026 Guomeiqing
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

struct AntigravityCLIQuotaObservation: Sendable {
    let quotas: [QuotaSnapshot]
    let planInference: AntigravityPlanInference?
}

struct AntigravityCLIModelObservation: Sendable {
    let hasAdvancedGeminiModel: Bool
    let observedAt: Date
    let expiresAt: Date

    func isCurrent(at date: Date) -> Bool {
        date >= observedAt && date < expiresAt
    }
}

enum AntigravityCLIQuotaReader {
    private static let maximumOutputBytes = 512 * 1_024
    private static let inferenceLifetime: TimeInterval = 10 * 60

    static func fetch(home: URL, observedAt: Date, calendar: Calendar) async -> AntigravityCLIQuotaObservation? {
        guard let executable = executable(home: home) else { return nil }
        return await fetch(executable: executable, observedAt: observedAt, calendar: calendar)
    }

    static func fetch(executable: URL, observedAt: Date, calendar: Calendar, timeout: TimeInterval = 15) async -> AntigravityCLIQuotaObservation? {
        let task = Task.detached(priority: .utility) {
            guard let data = run(executable: executable, arguments: ["usage", "--json"], timeout: timeout) else {
                return nil as AntigravityCLIQuotaObservation?
            }
            return parseObservation(data, observedAt: observedAt, calendar: calendar)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func fetchModels(home: URL, observedAt: Date) async -> AntigravityCLIModelObservation? {
        guard let executable = executable(home: home) else { return nil }
        return await fetchModels(executable: executable, observedAt: observedAt)
    }

    static func fetchModels(executable: URL, observedAt: Date, timeout: TimeInterval = 5) async -> AntigravityCLIModelObservation? {
        let task = Task.detached(priority: .utility) {
            guard let data = run(executable: executable, arguments: ["--output-format", "json", "models"], timeout: timeout) else {
                return nil as AntigravityCLIModelObservation?
            }
            return parseModels(data, observedAt: observedAt)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func executable(home: URL) -> URL? {
        var candidates = [home.appendingPathComponent(".gemini/bin/agy"), home.appendingPathComponent(".local/bin/agy")]
        candidates += [URL(fileURLWithPath: "/opt/homebrew/bin/agy"), URL(fileURLWithPath: "/usr/local/bin/agy")]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map { URL(fileURLWithPath: String($0)).appendingPathComponent("agy") }
        }
        return candidates.first { candidate in
            let values = try? candidate.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            return values?.isRegularFile == true && FileManager.default.isExecutableFile(atPath: candidate.path)
        }
    }

    /// A nil result denotes command/format failure; an empty array is a successful response without quotas.
    static func parse(_ data: Data, observedAt: Date, calendar: Calendar) -> [QuotaSnapshot]? {
        parseObservation(data, observedAt: observedAt, calendar: calendar)?.quotas
    }

    static func parseObservation(_ data: Data, observedAt: Date, calendar: Calendar) -> AntigravityCLIQuotaObservation? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["status"] as? String)?.uppercased() == "SUCCESS",
              let command = root["command"] as? [String: Any],
              let payload = command["data"] as? [String: Any],
              let groups = payload["groups"] as? [[String: Any]] else { return nil }

        var quotas: [QuotaSnapshot] = []
        var usedIDs: Set<String> = []
        let dateFormatter = ISO8601DateFormatter()
        for group in groups {
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                guard let rawID = bucket["id"] as? String,
                      let rawWindow = bucket["window"] as? String else { continue }
                let id = rawID.lowercased()
                let window: QuotaWindow
                let suffix: String
                switch rawWindow.lowercased() {
                case "5h": window = .fiveHour; suffix = "-5h"
                case "weekly": window = .weekly; suffix = "-weekly"
                default: continue
                }
                guard id.hasSuffix(suffix) else { continue }
                let prefix = String(id.dropLast(suffix.count))
                guard !prefix.isEmpty, prefix.utf8.count <= 24,
                      prefix.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else { continue }
                let snapshotID = "agy-\(prefix)-\(window.rawValue)"
                let fraction: Double?
                if let number = bucket["remaining_fraction"] as? NSNumber,
                   CFGetTypeID(number) != CFBooleanGetTypeID() {
                    fraction = number.doubleValue
                } else if let text = bucket["remaining_fraction"] as? String {
                    fraction = Double(text)
                } else {
                    fraction = nil
                }
                guard let remaining = fraction, remaining.isFinite, (0...1).contains(remaining) else { continue }

                var resetsAt: Date?
                if let rawReset = bucket["reset_time"], !(rawReset is NSNull) {
                    guard let resetText = rawReset as? String, !resetText.isEmpty else { continue }
                    dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                    resetsAt = dateFormatter.date(from: resetText)
                    if resetsAt == nil {
                        dateFormatter.formatOptions = [.withInternetDateTime]
                        resetsAt = dateFormatter.date(from: resetText)
                    }
                    guard let date = resetsAt, date > observedAt,
                          date.timeIntervalSince1970 < Double(Int64.max) / 1_000 else { continue }
                }
                guard usedIDs.insert(snapshotID).inserted else { continue }
                let resetText = resetsAt.map {
                    QuotaResetFormatter.string(resetsAtMilliseconds: Int64($0.timeIntervalSince1970 * 1_000),
                                               now: observedAt, calendar: calendar)
                } ?? "未提供"
                let groupName = prefix == "gemini" ? "Gemini" : prefix.uppercased()
                quotas.append(QuotaSnapshot(
                    id: snapshotID, title: window == .fiveHour ? "5 小时" : "7 天",
                    remaining: remaining, resetText: resetText, resetsAt: resetsAt,
                    observedAt: observedAt, provider: .antigravity, window: window,
                    group: groupName, observationSource: "AGY CLI 最近观测"
                ))
            }
        }
        return AntigravityCLIQuotaObservation(
            quotas: quotas,
            planInference: inferPlan(groups: groups, quotas: quotas, observedAt: observedAt)
        )
    }

    static func parseModels(_ data: Data, observedAt: Date) -> AntigravityCLIModelObservation? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["status"] as? String)?.uppercased() == "SUCCESS",
              let command = root["command"] as? [String: Any],
              (command["name"] as? String)?.lowercased() == "models",
              let payload = command["data"] as? [String: Any],
              let models = payload["models"] as? [[String: Any]], !models.isEmpty else { return nil }
        let ids = models.compactMap { $0["id"] as? String }
        guard ids.count == models.count, ids.allSatisfy({ !$0.isEmpty }) else { return nil }
        let advancedModels = ["gemini-4-neon", "gemini-4-carbon"]
        let suffixes = ["", "-low", "-medium", "-high", "-xhigh"]
        let hasAdvanced = ids.contains { id in
            let normalized = id.lowercased()
            return advancedModels.contains { model in suffixes.contains { normalized == model + $0 } }
        }
        return AntigravityCLIModelObservation(
            hasAdvancedGeminiModel: hasAdvanced,
            observedAt: observedAt,
            expiresAt: observedAt.addingTimeInterval(inferenceLifetime)
        )
    }

    private static func inferPlan(
        groups: [[String: Any]], quotas: [QuotaSnapshot], observedAt: Date
    ) -> AntigravityPlanInference? {
        let geminiGroups = groups.filter { group in
            let name = (group["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let buckets = group["buckets"] as? [[String: Any]] ?? []
            return name == "gemini models" || buckets.contains {
                ($0["id"] as? String)?.lowercased().hasPrefix("gemini-") == true
            }
        }
        guard geminiGroups.count == 1,
              let buckets = geminiGroups[0]["buckets"] as? [[String: Any]], !buckets.isEmpty else { return nil }

        var windows: Set<QuotaWindow> = []
        for bucket in buckets {
            guard let id = (bucket["id"] as? String)?.lowercased(),
                  let rawWindow = (bucket["window"] as? String)?.lowercased() else { return nil }
            let window: QuotaWindow
            switch (id, rawWindow) {
            case ("gemini-5h", "5h"): window = .fiveHour
            case ("gemini-weekly", "weekly"): window = .weekly
            default: return nil
            }
            guard windows.insert(window).inserted,
                  quotas.contains(where: { $0.group == "Gemini" && $0.window == window }) else { return nil }
        }

        let kind: AntigravityPlanInference.Kind = windows.contains(.fiveHour) ? .fiveHour : .weeklyOnly
        let relevantWindow: QuotaWindow = kind == .fiveHour ? .fiveHour : .weekly
        guard let quota = quotas.first(where: { $0.group == "Gemini" && $0.window == relevantWindow }) else { return nil }
        let expiresAt = min(observedAt.addingTimeInterval(inferenceLifetime), quota.resetsAt ?? .distantFuture)
        guard expiresAt > observedAt else { return nil }
        return AntigravityPlanInference(kind: kind, observedAt: observedAt, expiresAt: expiresAt)
    }

    // No shell, no inherited stdin/stderr, bounded output and time; the child has its own process group.
    private static func run(executable: URL, arguments commandArguments: [String], timeout: TimeInterval) -> Data? {
        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else { return nil }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        defer { Darwin.close(readFD) }
        let nullFD = Darwin.open("/dev/null", O_RDWR | O_CLOEXEC)
        guard nullFD >= 0 else { Darwin.close(writeFD); return nil }
        defer { Darwin.close(nullFD) }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { Darwin.close(writeFD); return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addclose(&actions, readFD)
        posix_spawn_file_actions_adddup2(&actions, nullFD, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, writeFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, nullFD, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&actions, writeFD)
        guard "/var/empty".withCString({ posix_spawn_file_actions_addchdir_np(&actions, $0) }) == 0 else {
            Darwin.close(writeFD)
            return nil
        }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { Darwin.close(writeFD); return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)

        let argumentStrings = [executable.path] + commandArguments
        var arguments: [UnsafeMutablePointer<CChar>?] = argumentStrings.map { strdup($0) } + [nil]
        defer { for argument in arguments where argument != nil { free(argument) } }
        var environment: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for entry in environment where entry != nil { free(entry) } }
        var pid: pid_t = 0
        let spawnResult = posix_spawn(&pid, executable.path, &actions, &attributes, &arguments, &environment)
        Darwin.close(writeFD)
        guard spawnResult == 0, pid > 0 else { return nil }
        var reaped = false
        var status: Int32 = 0
        func reap(until deadline: TimeInterval) -> Bool {
            while !reaped {
                let result = Darwin.waitpid(pid, &status, WNOHANG)
                if result == pid { reaped = true; return true }
                if result < 0 && errno != EINTR { reaped = true; return false }
                if ProcessInfo.processInfo.systemUptime >= deadline { return false }
                usleep(5_000)
            }
            return true
        }
        defer {
            if !reaped {
                _ = Darwin.kill(-pid, SIGTERM)
                if !reap(until: ProcessInfo.processInfo.systemUptime + 0.05) {
                    _ = Darwin.kill(-pid, SIGKILL)
                    _ = reap(until: ProcessInfo.processInfo.systemUptime + 0.2)
                }
            }
        }

        let flags = fcntl(readFD, F_GETFL)
        guard flags >= 0, fcntl(readFD, F_SETFL, flags | O_NONBLOCK) == 0 else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1_024)
        var reachedEOF = false
        while ProcessInfo.processInfo.systemUptime < deadline && !Task.isCancelled {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(readFD, $0.baseAddress!, $0.count) }
            if count > 0 {
                guard count <= maximumOutputBytes - data.count else { return nil }
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 {
                reachedEOF = true
                break
            } else if errno != EINTR {
                guard errno == EAGAIN || errno == EWOULDBLOCK else { return nil }
                var descriptor = pollfd(fd: readFD, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
                let result = Darwin.poll(&descriptor, 1, 50)
                if result < 0 && errno != EINTR { return nil }
                if descriptor.revents & Int16(POLLNVAL) != 0 { return nil }
            }
        }
        guard reachedEOF, !Task.isCancelled,
              reap(until: min(deadline, ProcessInfo.processInfo.systemUptime + 0.2)),
              (status & 0x7f) == 0, ((status >> 8) & 0xff) == 0 else { return nil }
        return data
    }
}
