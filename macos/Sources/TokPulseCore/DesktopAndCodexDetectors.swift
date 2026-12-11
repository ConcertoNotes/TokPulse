import Foundation

// MARK: - Claude Desktop

/// Claude Desktop is detected independently from Claude Code. We read ONLY non-secret
/// plain-text values: `lastKnownAccountUuid` and `planUsageLastTrayOpenAt` from config.json and
/// Desktop's own `plan-usage-history.json` (percent samples, no reset times). The encrypted OAuth
/// token cache, cookies and Keychain items are never touched.
///
/// Desktop only samples every 15 min while its menu-bar usage tray was interacted with in the
/// last 24 h (its log: "poll requires tray open within 86400000ms"); otherwise it records one
/// sample per launch, so the file can be hours old.
public struct ClaudeDesktopSnapshot: Sendable, Equatable {
    public var installed: Bool
    public var accountUuid: String?
    public var latestSample: Sample?
    public var historyFileFound: Bool
    /// Every sample in Desktop's own history file (seeds the quota history curve).
    public var allSamples: [Sample] = []
    /// Last time the user opened / refreshed Desktop's menu-bar usage tray.
    public var lastTrayOpenAt: Date? = nil

    /// Desktop keeps polling for 24 h after the tray was last used (observed in Desktop's log).
    public static let trayPollWindow: TimeInterval = 24 * 3600
    /// Desktop's background poll interval while active.
    public static let pollInterval: TimeInterval = 15 * 60

    public struct Sample: Sendable, Equatable {
        public var at: Date
        public var organizationUuid: String?
        public var fiveHourUsed: Double?
        public var sevenDayUsed: Double?
    }

    public static func read(paths: TokPulsePaths, appCandidates: [String] = ["/Applications/Claude.app"]) -> ClaudeDesktopSnapshot {
        let fm = FileManager.default
        let dataDir = paths.claudeDesktopDir
        let installed = appCandidates.contains { fm.fileExists(atPath: $0) } ||
            fm.fileExists(atPath: paths.home.appendingPathComponent("Applications/Claude.app").path)
        let config = JSON.object(at: dataDir.appendingPathComponent("config.json"))
        let account = config?.str("lastKnownAccountUuid")
        let historyURL = dataDir.appendingPathComponent("plan-usage-history.json")
        var all: [Sample] = []
        if let h = JSON.object(at: historyURL), let samples = h["samples"] as? [[String: Any]] {
            all = samples.compactMap { s -> Sample? in
                guard let t = s.num("t"), let d = DateParse.epoch(t) else { return nil }
                let u = s.dict("u")
                return Sample(at: d, organizationUuid: s.str("org"), fiveHourUsed: u?.num("fh"), sevenDayUsed: u?.num("sd"))
            }.sorted { $0.at < $1.at }
        }
        return ClaudeDesktopSnapshot(installed: installed || config != nil, accountUuid: account, latestSample: all.last,
                                     historyFileFound: fm.fileExists(atPath: historyURL.path), allSamples: all,
                                     lastTrayOpenAt: config?.num("planUsageLastTrayOpenAt").flatMap(DateParse.epoch))
    }

    /// Why the local record may lag, or nil while it is fresh.
    public func freshnessHint(now: Date = Date()) -> String? {
        guard let s = latestSample, now.timeIntervalSince(s.at) > Self.pollInterval + 5 * 60 else { return nil }
        if let t = lastTrayOpenAt, now.timeIntervalSince(t) < Self.trayPollWindow {
            return "Claude Desktop 约每 15 分钟记录一次额度；Desktop 未运行时不会更新"
        }
        return "Claude Desktop 已暂停后台记录：点菜单栏 Claude 图标 →「刷新」，之后 24 小时内每 15 分钟更新一次"
    }

    public var authState: AuthState? {
        guard installed else { return nil }
        var ev: [AuthEvidence] = []
        if accountUuid != nil { ev.append(.init("Claude Desktop", "本地配置记录了最近登录的账号标识")) }
        if let s = latestSample { ev.append(.init("Claude Desktop", "本地用量记录最近更新于 \(ISO8601DateFormatter().string(from: s.at))")) }
        let mode: AuthMode = accountUuid == nil ? .loggedOut : .officialSubscription
        return AuthState(client: .claudeDesktop, mode: mode, confidence: accountUuid == nil ? .weak : .configured,
                         evidence: ev, notes: accountUuid == nil ? ["未检测到 Claude Desktop 登录账号"] : [])
    }

    public var identity: AccountIdentity? {
        guard accountUuid != nil else { return nil }
        return AccountIdentity(accountUuid: accountUuid, organizationUuid: latestSample?.organizationUuid)
    }

    /// Panel account id of the Desktop card (never shared with a Claude Code card).
    public var accountId: String? { identity.map { "claude-desktop:" + ($0.accountUuid ?? "local") } }

    /// History samples for the account id used by the aggregator (only samples of the same organisation).
    public func historySamples(accountId: String) -> [UsageStore.QuotaSample] {
        let org = latestSample?.organizationUuid
        return allSamples.filter { org == nil || $0.organizationUuid == org }.flatMap { s -> [UsageStore.QuotaSample] in
            var out: [UsageStore.QuotaSample] = []
            if let v = s.fiveHourUsed { out.append(.init(account: accountId, window: "five_hour", at: s.at, used: v, resetsAt: nil, source: QuotaDataSource.claudeDesktopLocalHistory.rawValue)) }
            if let v = s.sevenDayUsed { out.append(.init(account: accountId, window: "seven_day", at: s.at, used: v, resetsAt: nil, source: QuotaDataSource.claudeDesktopLocalHistory.rawValue)) }
            return out
        }
    }

    public var windows: [QuotaWindow] {
        guard let s = latestSample else { return [] }
        var w: [QuotaWindow] = []
        if let v = s.fiveHourUsed {
            w.append(QuotaWindow(id: "five_hour", label: QuotaLabels.claude("five_hour"), usedPercent: v, resetsAt: nil,
                                 windowMinutes: 300, observedAt: s.at, source: .claudeDesktopLocalHistory))
        }
        if let v = s.sevenDayUsed {
            w.append(QuotaWindow(id: "seven_day", label: QuotaLabels.claude("seven_day"), usedPercent: v, resetsAt: nil,
                                 windowMinutes: 10080, observedAt: s.at, source: .claudeDesktopLocalHistory))
        }
        return w
    }
}

// MARK: - Codex

public struct CodexConfig: Sendable, Equatable {
    public var modelProvider: String?
    public var providerBaseUrlHost: String?
    public var forcedLoginMethod: String?

    /// Minimal TOML reader for the few keys we need (top-level and [model_providers.<id>]).
    public static func parse(_ text: String) -> CodexConfig {
        var top: [String: String] = [:]
        var providers: [String: [String: String]] = [:]
        var section: String? = nil
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.isEmpty { continue }
            if line.hasPrefix("[") {
                section = line.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")); continue
            }
            if let hash = line.range(of: " #") { line = String(line[..<hash.lowerBound]) }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            val = val.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if section == nil { top[key] = val }
            else if let s = section, s.hasPrefix("model_providers.") {
                let id = String(s.dropFirst("model_providers.".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                providers[id, default: [:]][key] = val
            }
        }
        var c = CodexConfig()
        c.modelProvider = top["model_provider"]
        c.forcedLoginMethod = top["forced_login_method"]
        if let p = c.modelProvider { c.providerBaseUrlHost = Redact.host(fromURL: providers[p]?["base_url"]) }
        return c
    }
}

public struct CodexAuthInputs: Sendable {
    public var codexHome: String
    public var authFileExists: Bool
    public var authMode: String?          // auth.json "auth_mode" when present
    public var hasStoredApiKey: Bool
    public var hasChatGPTTokens: Bool
    public var config: CodexConfig
    public var envApiKey: Bool
    public var envBaseUrlHost: String?
    public var appServer: CodexAppServer.Account?
    public var recentSessionProviders: [String]
    public var now: Date

    public init(codexHome: String, authFileExists: Bool, authMode: String?, hasStoredApiKey: Bool, hasChatGPTTokens: Bool,
                config: CodexConfig, envApiKey: Bool = false, envBaseUrlHost: String? = nil,
                appServer: CodexAppServer.Account? = nil, recentSessionProviders: [String] = [], now: Date = Date()) {
        self.codexHome = codexHome; self.authFileExists = authFileExists; self.authMode = authMode
        self.hasStoredApiKey = hasStoredApiKey; self.hasChatGPTTokens = hasChatGPTTokens; self.config = config
        self.envApiKey = envApiKey; self.envBaseUrlHost = envBaseUrlHost; self.appServer = appServer
        self.recentSessionProviders = recentSessionProviders; self.now = now
    }

    /// Reads auth.json key presence only — token values are never kept in memory beyond parsing.
    public static func collect(codexHome: URL, appServer: CodexAppServer.Account? = nil, recentSessionProviders: [String] = []) -> CodexAuthInputs {
        let authURL = codexHome.appendingPathComponent("auth.json")
        let auth = JSON.object(at: authURL)
        let tokens = auth?.dict("tokens")
        let cfgText = (try? String(contentsOf: codexHome.appendingPathComponent("config.toml"), encoding: .utf8)) ?? ""
        let env = ProcessInfo.processInfo.environment
        return CodexAuthInputs(
            codexHome: codexHome.path, authFileExists: auth != nil, authMode: auth?.str("auth_mode"),
            hasStoredApiKey: auth?.str("OPENAI_API_KEY") != nil,
            hasChatGPTTokens: tokens?.str("access_token") != nil || tokens?.str("refresh_token") != nil,
            config: CodexConfig.parse(cfgText),
            envApiKey: !(env["OPENAI_API_KEY"] ?? "").isEmpty || !(env["CODEX_API_KEY"] ?? "").isEmpty,
            envBaseUrlHost: Redact.host(fromURL: env["OPENAI_BASE_URL"]),
            appServer: appServer, recentSessionProviders: recentSessionProviders)
    }

    /// Whether the official ChatGPT subscription could be in effect (gates any account query).
    public var mayBeChatGPT: Bool {
        let provider = config.modelProvider ?? "openai"
        return provider == "openai" && (hasChatGPTTokens || authMode == "chatgpt")
    }
}

public enum CodexAuthResolver {
    public static func resolve(_ i: CodexAuthInputs, client: ClientKind = .codexCLI) -> (AuthState, AccountIdentity?) {
        var ev: [AuthEvidence] = []
        var notes: [String] = []
        let provider = i.config.modelProvider ?? "openai"
        ev.append(.init("config.toml", "model_provider=\(provider)"))
        ev.append(.init("auth.json", i.authFileExists
            ? "auth_mode=\(i.authMode ?? "-") apiKey=\(i.hasStoredApiKey) chatgptTokens=\(i.hasChatGPTTokens)" : "不存在"))
        var mode: AuthMode
        var host: String? = nil
        if provider != "openai" {
            mode = .thirdPartyApi; host = i.config.providerBaseUrlHost
        } else if let h = i.envBaseUrlHost, !h.hasSuffix("openai.com") {
            mode = .thirdPartyApi; host = h
        } else if let a = i.appServer, let t = a.type {
            ev.append(.init("codex app-server", "account.type=\(t)"))
            switch t {
            case "chatgpt": mode = .officialSubscription
            case "apiKey": mode = .officialApiKey
            case "signedOut": mode = .loggedOut
            default: mode = .unknown
            }
        } else if i.authMode == "chatgpt" || (i.hasChatGPTTokens && !i.hasStoredApiKey) {
            mode = .officialSubscription
        } else if i.hasStoredApiKey || i.authMode == "apikey" || i.envApiKey {
            mode = .officialApiKey
        } else {
            mode = i.authFileExists ? .unknown : .loggedOut
        }
        let observed = Set(i.recentSessionProviders)
        if observed.count > 1 || (observed.count == 1 && observed.first != provider) {
            ev.append(.init("会话日志", "近期会话的 model_provider: \(observed.sorted().joined(separator: ", "))"))
            if observed.contains(where: { $0 != provider }) && mode == .officialSubscription {
                mode = .mixedMode
                notes.append("近期有会话使用了其他模型服务商（可能来自不同 profile 或命令行覆盖）")
            }
        }
        let state = AuthState(client: client, mode: mode, confidence: i.appServer != nil ? .observed : .configured,
                              endpointHost: host, configDirectory: i.codexHome, evidence: ev, notes: notes, detectedAt: i.now)
        var identity: AccountIdentity? = nil
        if mode == .officialSubscription || mode == .mixedMode, let a = i.appServer, a.type == "chatgpt" {
            identity = AccountIdentity(accountUuid: nil, organizationUuid: nil, maskedEmail: a.maskedEmail,
                                       planLabel: Redact.planLabel(a.planType))
        }
        return (state, identity)
    }

    /// model_provider / originator of the most recent session files (first line only).
    public static func recentSessions(codexHome: URL, limit: Int = 8) -> (providers: [String], desktopSeen: Bool) {
        let root = codexHome.appendingPathComponent("sessions")
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return ([], false) }
        var files: [(URL, Date)] = []
        for case let u as URL in en where u.pathExtension == "jsonl" {
            let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            files.append((u, d))
        }
        var providers: [String] = []
        var desktop = false
        for (u, _) in files.sorted(by: { $0.1 > $1.1 }).prefix(limit) {
            guard let fh = try? FileHandle(forReadingFrom: u) else { continue }
            let head = (try? fh.read(upToCount: 64 * 1024)) ?? Data()
            try? fh.close()
            guard let nl = head.firstIndex(of: 0x0A),
                  let o = (try? JSONSerialization.jsonObject(with: head[..<nl])) as? [String: Any],
                  o.str("type") == "session_meta", let p = o.dict("payload") else { continue }
            if let mp = p.str("model_provider") { providers.append(mp) }
            if (p.str("originator") ?? "").localizedCaseInsensitiveContains("desktop") { desktop = true }
        }
        return (providers, desktop)
    }
}
