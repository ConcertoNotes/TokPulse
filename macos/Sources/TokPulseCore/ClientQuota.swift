import Foundation

extension ProviderFamily {
    var quotaClient: (name: String, executable: String, source: QuotaDataSource)? {
        switch self {
        case .kimi: return ("kimi", "kimi", .kimiClient)
        case .gemini: return ("gemini", "gemini", .geminiClient)
        case .copilot: return ("copilot", "copilot", .copilotClient)
        case .antigravity: return ("antigravity", "agy", .antigravityClient)
        default: return nil
        }
    }

    public var hasStandaloneQuota: Bool { quotaClient != nil }

    public var quotaHelp: (title: String, url: URL)? {
        let entry: (String, String)
        switch self {
        case .kimi: entry = ("Kimi 用量", "https://www.kimi.com/code/console")
        case .gemini: entry = ("Gemini 额度说明", "https://geminicli.com/docs/resources/quota-and-pricing/")
        case .copilot: entry = ("Copilot 用量", "https://github.com/settings/copilot")
        case .antigravity: entry = ("Antigravity 额度说明", "https://antigravity.google/docs/cli/commands/usage/")
        case .cursor: entry = ("Cursor 用量", "https://cursor.com/dashboard?tab=usage")
        case .dsh: entry = ("DeepSeek Harness 官网", "https://www.deepseek.com/harness")
        case .openCode: entry = ("OpenCode Go 用量", "https://opencode.ai/docs/go/#usage")
        case .devin: entry = ("Devin 用量", "https://app.devin.ai/settings/billing")
        default: return nil
        }
        return (entry.0, URL(string: entry.1)!)
    }
}

public struct ClientQuotaReading: Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case available, signInRequired, apiMode, clientMissing, runtimeMissing
        case unsupportedVersion, noQuota, unavailable, manual, disabled
    }

    public struct Count: Equatable, Sendable, Identifiable {
        public let id: String
        public let label: String
        /// A nil value represents an explicitly unlimited entitlement.
        public let remaining: String?
        public let resetsAt: Date?
    }

    public var status: Status
    public var windows: [QuotaWindow] = []
    public var counts: [Count] = []
    public var plan: String?
    public var observedAt: Date?
    public var ordinaryUsageAllowed: Bool?

    public var hasReading: Bool { !windows.isEmpty || !counts.isEmpty }

    var resets: [Date] { windows.compactMap(\.resetsAt) + counts.compactMap(\.resetsAt) }

    public func readStatus(now: Date) -> QuotaReadStatus {
        guard let at = observedAt, hasReading else { return .none }
        if resets.contains(where: { $0 <= now }) { return .waiting }
        if status != .available || windows.contains(where: { $0.isStale(now: now) }) ||
            (!counts.isEmpty && now.timeIntervalSince(at) > 30 * 60) { return .stale(at) }
        return .current(at)
    }

    func healthAccount(family: ProviderFamily, now: Date) -> AccountQuota? {
        guard status == .available else { return nil }
        let current = windows.filter { !$0.isStale(now: now) && !$0.isAwaitingUpdate(now: now) }
        guard !current.isEmpty else { return nil }
        return .init(id: "quota:\(family.rawValue)", family: family, identity: .init(planLabel: plan),
                     clients: [], windows: current, updatedAt: observedAt)
    }
}

/// Confined to the engine queue. Use the last attempt, not the last successful observation, to
/// throttle retries. A reset advances the next read once per reset timestamp.
struct ClientQuotaPoll {
    private(set) var reading: ClientQuotaReading?
    private(set) var isRunning = false
    private var lastAttempt: Date?
    private var failures = 0
    private var invalidated = false
    private let minimumDelay: TimeInterval = 30

    func dueAt(interval: TimeInterval, recoveredAt: Date?, now: Date) -> Date? {
        guard !isRunning && interval > 0 else { return nil }
        guard let lastAttempt else { return now }
        if invalidated { return lastAttempt + minimumDelay }
        let retry = failures == 0 ? interval : min(interval, 60 * pow(2, Double(min(failures - 1, 5))))
        var next = lastAttempt + retry
        if let reading, let at = reading.observedAt,
           let reset = reading.resets.filter({ $0 > at && $0 + 3 > lastAttempt }).min() {
            next = min(next, reset + 3)
        }
        if let recoveredAt, recoveredAt > lastAttempt { next = min(next, recoveredAt) }
        return max(lastAttempt + minimumDelay, next)
    }

    mutating func begin(now: Date, manual: Bool, interval: TimeInterval, recoveredAt: Date?) -> Bool {
        guard !isRunning else { return false }
        if manual {
            if let lastAttempt, now < lastAttempt + minimumDelay { return false }
        } else if dueAt(interval: interval, recoveredAt: recoveredAt, now: now).map({ $0 <= now }) != true {
            return false
        }
        lastAttempt = now
        isRunning = true
        invalidated = false
        return true
    }

    mutating func finish(_ result: ClientQuotaReading) {
        isRunning = false
        if result.status == .unavailable {
            failures = min(failures + 1, 6)
            if reading?.hasReading == true {
                reading?.status = .unavailable
                return
            }
        } else if result.status == .available, let observed = result.observedAt,
                  result.resets.contains(where: { $0 <= observed }) {
            // The backend is still reporting a window from the previous reset cycle.
            failures = min(failures + 1, 6)
        } else {
            failures = 0
        }
        reading = result
    }

    mutating func clearReading() {
        reading = nil
        failures = 0
        invalidated = true
    }
}

public enum ClientQuotaQuery {
    private struct Payload: Decodable {
        let status: ClientQuotaReading.Status
        let windows: [Window]?
        let plan: String?

        struct Window: Decodable {
            let id: String
            let label: String
            let usedPercent: Double?
            let resetAt: String?
            let minutes: Int?
            let remainingCount: String?
            let unlimited: Bool?
        }
    }

    public static func read(_ family: ProviderFamily, home: URL) -> ClientQuotaReading {
        guard let client = family.quotaClient else { return .init(status: .manual) }
        guard let executable = ProcessRunner.locate(client.executable, home: home) else { return .init(status: .clientMissing) }
        let adjacentNode = URL(fileURLWithPath: executable).deletingLastPathComponent().appendingPathComponent("node").path
        guard let node = ProcessRunner.locate("node", home: home, extra: [adjacentNode]) else { return .init(status: .runtimeMissing) }
        guard let script = Bundle.module.url(forResource: "client-quota", withExtension: "mjs") else { return .init(status: .unavailable) }
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "NODE_OPTIONS")
        environment["PATH"] = URL(fileURLWithPath: node).deletingLastPathComponent().path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        guard let output = ProcessRunner.run(node, [script.path, client.name, executable], env: environment, cwd: home, timeout: 14),
              output.status == 0 else { return .init(status: .unavailable) }
        return parse(output.stdout, family: family, now: .now)
    }

    static func parse(_ data: Data, family: ProviderFamily, now: Date) -> ClientQuotaReading {
        guard let client = family.quotaClient else { return .init(status: .manual) }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return .init(status: .unavailable) }
        guard payload.status == .available else { return .init(status: payload.status) }
        var state = ClientQuotaReading(status: .available, plan: payload.plan, observedAt: now)
        var seen = Set<String>()
        for item in payload.windows ?? [] where !item.id.isEmpty && !item.label.isEmpty {
            let reset = DateParse.flexible(item.resetAt)
            if let used = item.usedPercent, used.isFinite, (0...100).contains(used), seen.insert(item.id).inserted {
                state.windows.append(.init(id: item.id, label: item.label, usedPercent: used, resetsAt: reset,
                                           windowMinutes: item.minutes, observedAt: now, source: client.source))
            } else if item.unlimited == true || item.remainingCount.flatMap(UInt64.init) != nil {
                guard seen.insert(item.id).inserted else { continue }
                state.counts.append(.init(id: item.id, label: item.label, remaining: item.remainingCount, resetsAt: reset))
            }
        }
        return state.hasReading ? state : .init(status: .noQuota)
    }
}
