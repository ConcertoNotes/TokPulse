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

    public func selectedAccount(id: String?) -> AccountQuota? {
        accounts.first { $0.id == id } ?? accounts.first
    }

    /// Freshness belongs to the visible card, never an unrelated client or provider.
    public func quotaReadStatus(selectedID: String?, now: Date = Date()) -> QuotaReadStatus {
        guard let account = selectedAccount(id: selectedID) else { return .none }
        guard !account.windows.isEmpty else { return .waiting }
        if account.windows.contains(where: { $0.isAwaitingUpdate(now: now) }) { return .waiting }
        if let oldest = account.windows.filter({ $0.isStale(now: now) }).map(\.observedAt).min() { return .stale(oldest) }
        return .current(account.windows.map(\.observedAt).min()!)
    }
}

public enum QuotaReadStatus: Equatable, Sendable {
    case none, waiting, stale(Date), current(Date)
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
    public var todayTokens: Int64? = nil
    public var indexingUsageSources: Bool? = nil
    public var codexQuotaStatus: ClientQuotaReading.Status? = nil

    public func family(_ f: ProviderFamily) -> FamilySnapshot { f == .claude ? claude : codex }
}

public struct StatusLineSummary: Codable, Equatable, Sendable {
    public var installedConfigDirs: [String]
    public var lastCaptureAt: Date?
    public var helperAvailable: Bool
}

public enum QuotaAggregator {
    /// Builds Claude accounts from Claude Code (status line captures) and Claude Desktop (local
    /// history). Code and Desktop are always separate cards, each read from its own source and
    /// never mixed — even when they are logged into the same account. Several Claude Code config
    /// directories logged into the same account are still one card (same client, same source).
    public static func claudeAccounts(code: [(result: ClaudeAuthResult, captures: [StatusLineRecord])],
                                      desktop: ClaudeDesktopSnapshot?, now: Date = Date()) -> [AccountQuota] {
        var accounts: [AccountQuota] = []
        for (result, captures) in code {
            guard let identity = result.identity else { continue }   // API modes never get here
            let dir = result.state.configDirectory ?? ""
            let latest = captures.filter { $0.configDir == dir && !$0.windows.isEmpty }.max { $0.capturedAt < $1.capturedAt }
            var notes = result.identityWarning.map { [$0] } ?? []
            if latest == nil {
                notes.append("尚无额度数据：Claude Code 下次回复后，状态栏会推送 5 小时 / 每周额度")
            }
            // Old versions attached every capture in a directory to oauthAccount. Do not
            // reuse that contaminated history. Without a verified account UUID, isolate
            // history by session instead of mixing unrelated logins in the same directory.
            let id: String
            if let uuid = identity.accountUuid {
                id = "claude-code:v2:" + uuid + ":" + (identity.organizationUuid ?? "unknown")
            } else {
                id = "claude-code:session:" + Redact.hash(dir + ":" + (latest?.session ?? "pending") + ":" + (identity.planLabel ?? ""))
            }
            if let i = accounts.firstIndex(where: { $0.identity.reliablyMatches(identity) }) {
                // Two config dirs logged into the same account: one quota pool, keep the freshest windows.
                accounts[i].windows = mergeWindows(accounts[i].windows, latest?.windows ?? [])
                accounts[i].updatedAt = max(accounts[i].updatedAt ?? .distantPast, latest?.capturedAt ?? .distantPast)
                if latest != nil { accounts[i].notes.removeAll { $0.hasPrefix("尚无额度数据") } }
            } else {
                accounts.append(AccountQuota(id: id, family: .claude, identity: identity, clients: [.claudeCode],
                                             windows: latest?.windows ?? [], updatedAt: latest?.capturedAt, notes: notes))
            }
        }
        if let desktop, let did = desktop.identity, desktop.authState?.mode == .officialSubscription {
            let dWindows = desktop.windows
            // Borrow the masked email / plan only from a Claude Code login record whose identity reliably matches.
            let record = code.compactMap { $0.result.accountRecord }.first { $0.reliablyMatches(did) }
            var identity = did
            identity.maskedEmail = record?.maskedEmail
            identity.planLabel = record?.planLabel
            var notes: [String] = []
            if dWindows.isEmpty { notes.append("Claude Desktop 尚未在本地记录额度数据，可打开官方用量页面查看") }
            else if let hint = desktop.freshnessHint(now: now) { notes.append(hint) }
            accounts.append(AccountQuota(id: desktop.accountId ?? "claude-desktop:local", family: .claude, identity: identity,
                                         clients: [.claudeDesktop], windows: dWindows,
                                         updatedAt: desktop.latestSample?.at, notes: notes))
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
    /// contribute (no fictional quota). Old or post-reset values are not "reliable" (`QuotaWindow.isReliable`).
    public static func health(accounts: [AccountQuota], tightest: Bool = true, now: Date = Date(),
                              warningBelow: Double = 30, criticalBelow: Double = 10) -> (HealthLevel, String?) {
        var candidates: [(QuotaWindow, AccountQuota)] = []
        for a in accounts {
            for w in a.windows where w.isReliable(now: now) {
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
    public var accountRecord: AccountIdentity? { recordIdentity ?? identity }
}
