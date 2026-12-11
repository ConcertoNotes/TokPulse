import Foundation

// MARK: - Clients

public enum ClientKind: String, Codable, CaseIterable, Sendable {
    case claudeCode
    case claudeDesktop
    case codexCLI
    case codexDesktop

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .claudeDesktop: return "Claude Desktop"
        case .codexCLI: return "Codex CLI"
        case .codexDesktop: return "Codex Desktop"
        }
    }
}

/// The tool that wrote the usage record, independent of the model it used.
public enum ProviderFamily: String, Codable, CaseIterable, Sendable {
    case claude
    case codex
    case antigravity
    case cursor
    case dsh
    case gemini = "gemini-cli"
    case kimi = "kimi-code"
    case openCode = "opencode"
    case copilot = "copilot-cli"
    case devin

    public static let quotaFamilies: [Self] = [.claude, .codex, .kimi, .gemini, .copilot, .antigravity]
    public static let panelSources = quotaFamilies + allCases.filter { !quotaFamilies.contains($0) }

    public var usageName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .cursor: return "Cursor"
        case .dsh: return "DeepSeek Harness"
        case .gemini: return "Gemini CLI"
        case .kimi: return "Kimi Code"
        case .openCode: return "OpenCode"
        case .copilot: return "GitHub Copilot CLI"
        case .devin: return "Devin Local / CLI"
        }
    }
}

// MARK: - Authentication

/// Authentication state of one client/config directory. See AUTH_DETECTION.md.
public enum AuthMode: String, Codable, Sendable {
    case officialSubscription
    case officialApiKey
    case thirdPartyApi
    case cloudProvider
    case mixedMode
    case loggedOut
    case expired
    case unknown

    /// Only an official subscription can ever carry account-level quota.
    public var carriesSubscriptionQuota: Bool { self == .officialSubscription }

    /// API-style modes: show token/cost, never quota.
    public var isApiMode: Bool {
        switch self {
        case .officialApiKey, .thirdPartyApi, .cloudProvider: return true
        default: return false
        }
    }

    public var label: String {
        switch self {
        case .officialSubscription: return "官方订阅"
        case .officialApiKey: return "官方 API Key"
        case .thirdPartyApi: return "第三方 API"
        case .cloudProvider: return "云服务商"
        case .mixedMode: return "混合模式"
        case .loggedOut: return "未登录"
        case .expired: return "登录已过期"
        case .unknown: return "未知"
        }
    }
}

/// How sure we are about an AuthMode.
public enum AuthConfidence: String, Codable, Sendable {
    /// Seen in a live Claude Code session environment (status line helper).
    case observed
    /// Derived from `claude auth status` + effective settings files.
    case configured
    /// Only indirect evidence (files present); never enough to claim a mode.
    case weak
}

public struct AuthEvidence: Codable, Hashable, Sendable {
    public var source: String
    public var detail: String
    public init(_ source: String, _ detail: String) { self.source = source; self.detail = detail }
}

public struct AuthState: Codable, Equatable, Sendable {
    public var client: ClientKind
    public var mode: AuthMode
    public var confidence: AuthConfidence
    /// Desensitized endpoint host for API modes (e.g. "api.example.com", "100.71.*.*").
    public var endpointHost: String?
    /// Cloud provider name for cloudProvider mode.
    public var cloudProvider: String?
    /// Config directory (Claude Code / Codex home) this state applies to.
    public var configDirectory: String?
    public var evidence: [AuthEvidence]
    public var notes: [String]
    public var detectedAt: Date

    public init(client: ClientKind, mode: AuthMode, confidence: AuthConfidence,
                endpointHost: String? = nil, cloudProvider: String? = nil,
                configDirectory: String? = nil, evidence: [AuthEvidence] = [],
                notes: [String] = [], detectedAt: Date = Date()) {
        self.client = client; self.mode = mode; self.confidence = confidence
        self.endpointHost = endpointHost; self.cloudProvider = cloudProvider
        self.configDirectory = configDirectory; self.evidence = evidence
        self.notes = notes; self.detectedAt = detectedAt
    }

    /// Equality that ignores timestamps so the UI only updates on real changes.
    public static func == (a: AuthState, b: AuthState) -> Bool {
        a.client == b.client && a.mode == b.mode && a.confidence == b.confidence &&
        a.endpointHost == b.endpointHost && a.cloudProvider == b.cloudProvider &&
        a.configDirectory == b.configDirectory && a.evidence == b.evidence && a.notes == b.notes
    }
}

// MARK: - Account identity

/// Non-secret identifiers used to decide whether two clients share an account.
public struct AccountIdentity: Codable, Hashable, Sendable {
    public var accountUuid: String?
    public var organizationUuid: String?
    /// Already desensitized (e.g. "x***@gmail.com"). Raw emails are never stored.
    public var maskedEmail: String?
    /// e.g. "Pro", "Max", "Team" — derived from what the client reports, never guessed.
    public var planLabel: String?

    public init(accountUuid: String? = nil, organizationUuid: String? = nil,
                maskedEmail: String? = nil, planLabel: String? = nil) {
        self.accountUuid = accountUuid?.lowercased()
        self.organizationUuid = organizationUuid?.lowercased()
        self.maskedEmail = maskedEmail
        self.planLabel = planLabel
    }

    /// Two identities are the same account only when the account UUID matches and,
    /// if both sides know the organization, the organization matches too.
    public func reliablyMatches(_ other: AccountIdentity) -> Bool {
        guard let a = accountUuid, let b = other.accountUuid, a == b else { return false }
        if let oa = organizationUuid, let ob = other.organizationUuid, oa != ob { return false }
        return true
    }

    public var shortId: String? {
        guard let a = accountUuid, a.count >= 4 else { return nil }
        return String(a.suffix(4))
    }
}

// MARK: - Quota

public enum QuotaDataSource: String, Codable, Sendable {
    /// Claude Code status line JSON `rate_limits` (documented, official).
    case claudeStatusLine
    /// Claude Desktop's own local plan usage history file (read-only, undocumented format).
    case claudeDesktopLocalHistory
    /// `codex app-server` JSON-RPC `account/rateLimits/read` (official CLI interface).
    case codexAppServer
    /// `rate_limits` attached to `token_count` events in Codex session logs.
    case codexSessionLog
    case kimiClient
    case geminiClient
    case copilotClient
    case antigravityClient

    public var label: String {
        switch self {
        case .claudeStatusLine: return "Claude Code 状态栏"
        case .claudeDesktopLocalHistory: return "Claude Desktop 本地记录"
        case .codexAppServer: return "Codex 官方接口"
        case .codexSessionLog: return "Codex 会话日志"
        case .kimiClient: return "Kimi Code"
        case .geminiClient: return "Gemini CLI"
        case .copilotClient: return "Copilot CLI"
        case .antigravityClient: return "Antigravity CLI"
        }
    }
}

public struct QuotaWindow: Codable, Hashable, Sendable, Identifiable {
    /// Stable id: "five_hour", "seven_day", "seven_day_opus", "primary", ...
    public var id: String
    public var label: String
    public var usedPercent: Double
    public var resetsAt: Date?
    public var windowMinutes: Int?
    /// When this specific value was observed.
    public var observedAt: Date
    public var source: QuotaDataSource
    /// Recent observations of this window (oldest first, ≤ 60 points) for the sparkline.
    public var history: [QuotaPoint]? = nil
    /// Burn-rate projection computed from `history`.
    public var forecast: QuotaForecast? = nil

    public init(id: String, label: String, usedPercent: Double, resetsAt: Date?,
                windowMinutes: Int? = nil, observedAt: Date, source: QuotaDataSource) {
        self.id = id; self.label = label
        self.usedPercent = max(0, min(100, usedPercent))
        self.resetsAt = resetsAt; self.windowMinutes = windowMinutes
        self.observedAt = observedAt; self.source = source
    }

    public var remainingPercent: Double { 100 - usedPercent }

    /// After the reset time passes, the observed value is no longer valid; we do not
    /// assume the window went back to 100% until a new observation arrives.
    public func isAwaitingUpdate(now: Date = Date()) -> Bool {
        if let r = resetsAt { return r <= now }
        return false
    }

    /// How long a reading still describes the present: 30 min for windows of 5 h or less,
    /// 3 h for weekly windows. Older readings are shown grey with their age.
    public var freshFor: TimeInterval { (windowMinutes ?? 300) <= 300 ? 30 * 60 : 3 * 3600 }

    public func isStale(now: Date = Date()) -> Bool { now.timeIntervalSince(observedAt) > freshFor }

    /// Usable for the overall health colour: not past its reset and at most 3 × `freshFor` old.
    public func isReliable(now: Date = Date()) -> Bool {
        !isAwaitingUpdate(now: now) && now.timeIntervalSince(observedAt) <= 3 * freshFor
    }
}

public struct QuotaPoint: Codable, Hashable, Sendable {
    public var at: Date
    public var used: Double
    public init(at: Date, used: Double) { self.at = at; self.used = used }
}

/// "At the current pace, when does this window run out?" — only from real observations.
public struct QuotaForecast: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case exhausted              // already at 100 %
        case exhaustsBeforeReset    // projected to run out before the window resets
        case safeUntilReset         // projected to last until the reset
        case exhaustsAt             // projection without a known reset time
        case idle                   // usage not increasing recently
        case insufficientData       // < 2 observations / too short a span
        case staleData              // latest observation too old to project from
    }
    public var kind: Kind
    /// Percentage points consumed per hour (linear fit over the recent observations).
    public var ratePerHour: Double?
    public var exhaustAt: Date?
    /// How much observation time the projection is based on.
    public var basisMinutes: Int?
    public init(kind: Kind, ratePerHour: Double? = nil, exhaustAt: Date? = nil, basisMinutes: Int? = nil) {
        self.kind = kind; self.ratePerHour = ratePerHour; self.exhaustAt = exhaustAt; self.basisMinutes = basisMinutes
    }
}

public enum Freshness: String, Codable, Sendable {
    case live      // < 10 min
    case recent    // < 6 h
    case stale     // older
    case none
    public static func of(_ date: Date?, now: Date = Date()) -> Freshness {
        guard let d = date else { return .none }
        let age = now.timeIntervalSince(d)
        if age < 600 { return .live }
        if age < 6 * 3600 { return .recent }
        return .stale
    }
}

/// One account's quota as shown in the panel (possibly merged from several clients).
public struct AccountQuota: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var family: ProviderFamily
    public var identity: AccountIdentity
    public var clients: [ClientKind]
    public var windows: [QuotaWindow]
    public var updatedAt: Date?
    public var notes: [String]

    public init(id: String, family: ProviderFamily, identity: AccountIdentity, clients: [ClientKind],
                windows: [QuotaWindow], updatedAt: Date?, notes: [String] = []) {
        self.id = id; self.family = family; self.identity = identity; self.clients = clients
        self.windows = windows; self.updatedAt = updatedAt; self.notes = notes
    }

    public var displayTitle: String {
        if let e = identity.maskedEmail { return e }
        if let s = identity.shortId { return "账号 …\(s)" }
        if clients == [.claudeCode] { return "Claude Code" }
        if clients.isEmpty { return family.usageName }
        return "官方账号"
    }
}

// MARK: - Health

public enum HealthLevel: String, Codable, Comparable, Sendable {
    case unknown, ok, warning, critical

    private var rank: Int {
        switch self { case .unknown: 0; case .ok: 1; case .warning: 2; case .critical: 3 }
    }
    public static func < (a: HealthLevel, b: HealthLevel) -> Bool { a.rank < b.rank }

    public static func forRemaining(_ remaining: Double, warningBelow: Double = 30, criticalBelow: Double = 10) -> HealthLevel {
        if remaining < criticalBelow { return .critical }
        if remaining <= warningBelow { return .warning }
        return .ok
    }
}

// MARK: - Usage

public struct TokenCounts: Codable, Equatable, Sendable {
    public var input: Int64 = 0          // non-cached input
    public var output: Int64 = 0         // includes reasoning for Codex
    public var cacheWrite5m: Int64 = 0
    public var cacheWrite1h: Int64 = 0
    public var cacheRead: Int64 = 0
    public var reasoning: Int64 = 0      // informational subset of output (Codex)
    public var requests: Int64 = 0

    public init() {}

    public var cacheWrite: Int64 { cacheWrite5m + cacheWrite1h }
    public var total: Int64 { input + output + cacheWrite + cacheRead }
    /// Share of prompt tokens served from cache.
    public var cacheHitRate: Double? {
        let prompt = input + cacheWrite + cacheRead
        return prompt > 0 ? Double(cacheRead) / Double(prompt) : nil
    }

    public static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        var r = TokenCounts()
        r.input = a.input + b.input; r.output = a.output + b.output
        r.cacheWrite5m = a.cacheWrite5m + b.cacheWrite5m; r.cacheWrite1h = a.cacheWrite1h + b.cacheWrite1h
        r.cacheRead = a.cacheRead + b.cacheRead; r.reasoning = a.reasoning + b.reasoning
        r.requests = a.requests + b.requests
        return r
    }
}

public struct ModelUsage: Codable, Equatable, Sendable, Identifiable {
    public var id: String { model }
    public var model: String
    public var tokens: TokenCounts
    public var costUSD: Double
}

public struct DayUsage: Codable, Equatable, Sendable, Identifiable {
    public var id: String { day }
    /// Local calendar day "yyyy-MM-dd".
    public var day: String
    public var tokens: TokenCounts
    public var costUSD: Double
}

public struct UsageSummary: Codable, Equatable, Sendable {
    public var family: ProviderFamily
    public var today: TokenCounts
    public var todayCostUSD: Double
    public var todayByModel: [ModelUsage]
    public var unpricedModels: [String]
    public var lastEventAt: Date?
    public init(family: ProviderFamily) {
        self.family = family; today = TokenCounts(); todayCostUSD = 0
        todayByModel = []; unpricedModels = []; lastEventAt = nil
    }
}

public struct MonthBilling: Codable, Equatable, Sendable {
    public var family: ProviderFamily
    /// "yyyy-MM"
    public var month: String
    public var days: [DayUsage]
    public var totalCostUSD: Double
    /// Average over days that actually had usage (the "活跃天数").
    public var averageDailyCostUSD: Double
    public var activeDays: Int
    public var peakDay: DayUsage?
    public var tokens: TokenCounts
}

public struct MonthSummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String { month }
    public var month: String
    public var costUSD: Double
    public var tokens: Int64
}

// MARK: - Time-range usage

public enum UsageGranularity: String, Codable, Sendable { case hour, day }

public struct UsageBucket: Codable, Equatable, Sendable, Identifiable {
    public var id: Date { start }
    /// "2026-12-06T14" (hour) or "2026-12-06" (day), local time.
    public var key: String
    public var start: Date
    public var tokens: TokenCounts
    public var costUSD: Double
}

public struct RangeReport: Codable, Equatable, Sendable {
    /// Both providers when nil.
    public var family: ProviderFamily?
    public var from: Date
    public var to: Date
    public var granularity: UsageGranularity
    public var buckets: [UsageBucket]
    public var totalCostUSD: Double
    public var tokens: TokenCounts
    /// Buckets that had any usage.
    public var activeBuckets: Int
    /// Average cost over active buckets.
    public var averagePerActiveUSD: Double
    public var peak: UsageBucket?
    public var byModel: [ModelUsage]
    public var unpricedModels: [String]
    public var recentMonths: [MonthSummary] = []
}
