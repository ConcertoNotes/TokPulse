import Foundation

/// Account-level view of one provider family, ready for the panel. This struct (encoded as
/// JSON) is also the shared data protocol between the macOS and Windows implementations;
/// see protocol/snapshot.schema.json.
public struct FamilySnapshot: Codable, Equatable, Sendable {
    public var family: ProviderFamily
    /// One entry per detected client / config directory.
    public var auth: [AuthState]
    /// Official accounts that carry subscription quota (merged across clients when the
    /// identity is reliably the same). Empty in pure API mode — the UI then hides the quota area.
    public var accounts: [AccountQuota]
    /// Set when the primary CLI client uses an API-style mode.
    public var apiMode: ApiModeInfo?
    public var usage: UsageSummary
    public var dataNotes: [String]

    public var showQuotaSection: Bool { !accounts.isEmpty }
}

public struct ApiModeInfo: Codable, Equatable, Sendable {
    public var client: ClientKind
    public var mode: AuthMode
    public var label: String
    public var endpointHost: String?
}

public struct MonitorSnapshot: Codable, Equatable, Sendable {
    public var schema = "tokpulse.snapshot/1"
    public var generatedAt: Date
    public var claude: FamilySnapshot
    public var codex: FamilySnapshot
    public var health: HealthLevel
    public var healthReason: String?
    public var statusLine: StatusLineSummary

    public func family(_ f: ProviderFamily) -> FamilySnapshot { f == .claude ? claude : codex }
}

public struct StatusLineSummary: Codable, Equatable, Sendable {
    public var installedConfigDirs: [String]
    public var lastCaptureAt: Date?
    public var helperAvailable: Bool
}

public enum QuotaAggregator {
    /// Builds Claude accounts from Claude Code (status line captures) and Claude Desktop
    /// (local history). Merges only when identities reliably match (scenario A); otherwise
    /// keeps independent account sources (scenarios B/C/D).
    public static func claudeAccounts(code: [(result: ClaudeAuthResult, captures: [StatusLineRecord])],
                                      desktop: ClaudeDesktopSnapshot?, now: Date = Date()) -> [AccountQuota] {
        var accounts: [AccountQuota] = []
        for (result, captures) in code {
            guard let identity = result.identity else { continue }   // API modes never get here
            let dir = result.state.configDirectory ?? ""
            let latest = captures.filter { $0.configDir == dir && !$0.windows.isEmpty }.max { $0.capturedAt < $1.capturedAt }
            var notes: [String] = []
            if latest == nil {
                notes.append("尚无额度数据：启用 Claude Code 状态栏集成后，下次 Claude Code 响应时即可获得 5 小时 / 每周额度")
            }
            let id = identity.accountUuid ?? "claude-code:\(Redact.hash(dir))"
            if let i = accounts.firstIndex(where: { $0.identity.reliablyMatches(identity) }) {
                // Two config dirs logged into the same account: one quota pool, keep the freshest windows.
                accounts[i].windows = mergeWindows(accounts[i].windows, latest?.windows ?? [])
                accounts[i].updatedAt = max(accounts[i].updatedAt ?? .distantPast, latest?.capturedAt ?? .distantPast)
            } else {
                accounts.append(AccountQuota(id: id, family: .claude, identity: identity, clients: [.claudeCode],
                                             windows: latest?.windows ?? [], updatedAt: latest?.capturedAt, notes: notes))
            }
        }
        if let desktop, let did = desktop.identity, desktop.authState?.mode == .officialSubscription {
            let dWindows = desktop.windows
            if let i = accounts.firstIndex(where: { $0.identity.reliablyMatches(did) }) {
                // Scenario A: same account — one panel, quota counted once.
                accounts[i].clients.append(.claudeDesktop)
                accounts[i].windows = mergeWindows(accounts[i].windows, dWindows)
                accounts[i].updatedAt = [accounts[i].updatedAt, desktop.latestSample?.at].compactMap { $0 }.max()
                if !dWindows.isEmpty { accounts[i].notes.removeAll { $0.hasPrefix("尚无额度数据") } }
            } else {
                // Scenario B/C/D: independent Desktop account source. Borrow the masked email only when
                // the identity reliably matches a known Claude Code login record.
                var identity = did
                identity.maskedEmail = code.compactMap { $0.result.accountRecord }.first { $0.reliablyMatches(did) }?.maskedEmail
                identity.planLabel = code.compactMap { $0.result.accountRecord }.first { $0.reliablyMatches(did) }?.planLabel
                var notes: [String] = []
                if dWindows.isEmpty { notes.append("Claude Desktop 尚未在本地记录额度数据，可打开官方用量页面查看") }
                else { notes.append("数据来自 Claude Desktop 的本地用量记录，不含重置时间") }
                accounts.append(AccountQuota(id: did.accountUuid ?? "claude-desktop", family: .claude, identity: identity,
                                             clients: [.claudeDesktop], windows: dWindows,
                                             updatedAt: desktop.latestSample?.at, notes: notes))
            }
        }
        return accounts
    }

    /// Per window id keep the most recent observation. A reset time observed earlier still
    /// applies to a newer observation of the same window if that reset has not happened yet.
    public static func mergeWindows(_ a: [QuotaWindow], _ b: [QuotaWindow]) -> [QuotaWindow] {
        var byId: [String: QuotaWindow] = [:]
        for w in a + b {
            guard let cur = byId[w.id] else { byId[w.id] = w; continue }
            var newer = w.observedAt > cur.observedAt ? w : cur
            let older = w.observedAt > cur.observedAt ? cur : w
            if newer.resetsAt == nil, let r = older.resetsAt, r > newer.observedAt { newer.resetsAt = r }
            byId[w.id] = newer
        }
        return byId.values.sorted { QuotaLabels.order($0.id) < QuotaLabels.order($1.id) || ($0.id < $1.id && QuotaLabels.order($0.id) == QuotaLabels.order($1.id)) }
    }

    /// Overall health = tightest reliable window across official accounts. API modes never
    /// contribute (no fictional quota). Stale or post-reset values are not "reliable".
    public static func health(accounts: [AccountQuota], tightest: Bool = true, now: Date = Date(),
                              warningBelow: Double = 30, criticalBelow: Double = 10) -> (HealthLevel, String?) {
        var candidates: [(QuotaWindow, AccountQuota)] = []
        for a in accounts {
            for w in a.windows where !w.isAwaitingUpdate(now: now) && now.timeIntervalSince(w.observedAt) < 12 * 3600 {
                candidates.append((w, a))
            }
        }
        guard !candidates.isEmpty else {
            let newest = accounts.flatMap(\.windows).map(\.observedAt).max()
            if let newest { return (.unknown, "额度数据更新于\(ageText(now.timeIntervalSince(newest)))，状态暂不可信") }
            return (.unknown, accounts.isEmpty ? "没有官方订阅额度（API 模式或未连接）" : "暂无可靠的额度数据")
        }
        let pick = tightest ? candidates.min { $0.0.remainingPercent < $1.0.remainingPercent }! : candidates[0]
        let level = HealthLevel.forRemaining(pick.0.remainingPercent, warningBelow: warningBelow, criticalBelow: criticalBelow)
        return (level, "\(pick.1.displayTitle) · \(pick.0.label) 剩余 \(Int(pick.0.remainingPercent.rounded()))%")
    }
}

func ageText(_ s: TimeInterval) -> String {
    if s < 3600 { return " \(Int(s / 60)) 分钟前" }
    if s < 86400 { return " \(Int(s / 3600)) 小时前" }
    return " \(Int(s / 86400)) 天前"
}

extension ClaudeAuthResult {
    /// The login record identity regardless of mode (used ONLY to label a Desktop account whose
    /// UUID reliably matches; never to show quota for an API-mode Claude Code).
    public var accountRecord: AccountIdentity? { identity ?? recordIdentity }
}
