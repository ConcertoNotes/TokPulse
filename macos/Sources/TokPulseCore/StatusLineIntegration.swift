import Foundation

/// One whitelisted status line capture written by `tokpulse-statusline`.
public struct StatusLineRecord: Sendable, Equatable {
    public struct Env: Sendable, Equatable {
        public var useBedrock = false, useVertex = false, useFoundry = false
        public var apiKey = false, authToken = false, oauthTokenEnv = false
        public var baseUrlHost: String?
    }
    public var session: String
    public var capturedAt: Date
    public var configDir: String
    public var version: String?
    public var env: Env
    public var windows: [QuotaWindow]
    public var gatewaySpendLimit: Bool

    public static func parse(_ o: [String: Any]) -> StatusLineRecord? {
        guard o.str("schema") == "tokpulse.statusline/1", let session = o.str("session"),
              let ts = o.num("capturedAt"), let dir = o.str("configDir") else { return nil }
        let captured = Date(timeIntervalSince1970: ts)
        var e = Env()
        if let ev = o.dict("env") {
            e.useBedrock = ev.bool("useBedrock") ?? false; e.useVertex = ev.bool("useVertex") ?? false
            e.useFoundry = ev.bool("useFoundry") ?? false; e.apiKey = ev.bool("apiKey") ?? false
            e.authToken = ev.bool("authToken") ?? false; e.oauthTokenEnv = ev.bool("oauthTokenEnv") ?? false
            e.baseUrlHost = ev.str("baseUrlHost")
        }
        var windows: [QuotaWindow] = []
        for (key, v) in o.dict("rateLimits") ?? [:] {
            guard key != "spend_limit", let w = v as? [String: Any], let used = w.num("usedPercentage") else { continue }
            windows.append(QuotaWindow(id: key, label: QuotaLabels.claude(key), usedPercent: used,
                                       resetsAt: DateParse.flexible(w["resetsAt"]), windowMinutes: QuotaLabels.claudeMinutes(key),
                                       observedAt: captured, source: .claudeStatusLine))
        }
        windows.sort { QuotaLabels.order($0.id) < QuotaLabels.order($1.id) }
        return StatusLineRecord(session: session, capturedAt: captured, configDir: dir, version: o.str("version"),
                                env: e, windows: windows, gatewaySpendLimit: o.bool("gatewaySpendLimit") ?? false)
    }

    /// What this live session tells us about its own authentication.
    public var observedMode: (mode: AuthMode, host: String?, cloud: String?)? {
        if !windows.isEmpty { return (.officialSubscription, nil, nil) }
        if gatewaySpendLimit { return (.cloudProvider, nil, "Claude apps gateway") }
        if env.useBedrock { return (.cloudProvider, nil, "Amazon Bedrock") }
        if env.useVertex { return (.cloudProvider, nil, "Google Vertex AI") }
        if env.useFoundry { return (.cloudProvider, nil, "Microsoft Foundry") }
        let custom = env.baseUrlHost.map { !ClaudeEndpoints.isOfficial(host: $0) } ?? false
        if custom { return (.thirdPartyApi, env.baseUrlHost, nil) }
        if env.authToken || env.apiKey { return (.officialApiKey, env.baseUrlHost, nil) }
        // No env override and no rate_limits yet: either a subscription session before its first
        // response, or an apiKeyHelper session. Not enough to decide.
        return nil
    }
}

public enum QuotaLabels {
    public static func claude(_ key: String) -> String {
        switch key {
        case "five_hour": return "5 小时额度"
        case "seven_day": return "每周额度"
        case "seven_day_opus": return "每周 Opus 额度"
        case "seven_day_sonnet": return "每周 Sonnet 额度"
        default:
            return key.replacingOccurrences(of: "seven_day_", with: "每周 ").replacingOccurrences(of: "_", with: " ")
        }
    }
    public static func claudeMinutes(_ key: String) -> Int? {
        if key == "five_hour" { return 300 }
        if key.hasPrefix("seven_day") { return 10080 }
        return nil
    }
    public static func forMinutes(_ m: Int?) -> String {
        guard let m, m > 0 else { return "额度" }
        if m == 10080 { return "每周额度" }
        if m % 1440 == 0 { return "\(m / 1440) 天额度" }
        if m % 60 == 0 { return "\(m / 60) 小时额度" }
        return "\(m) 分钟额度"
    }
    static func order(_ id: String) -> Int {
        switch id { case "five_hour", "primary": 0; case "seven_day", "secondary": 1; default: 2 }
    }
}

public enum ClaudeEndpoints {
    public static func isOfficial(host: String) -> Bool {
        let h = host.lowercased()
        return h == "api.anthropic.com" || h.hasSuffix(".anthropic.com") || h == "anthropic.com"
    }
}

/// Reads the capture directory. Old captures (> 14 days) are deleted.
public struct StatusLineReader {
    public let dir: URL
    public init(dir: URL) { self.dir = dir }

    public func records(now: Date = Date()) -> [StatusLineRecord] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        var out: [StatusLineRecord] = []
        for f in files where f.pathExtension == "json" {
            guard let o = JSON.object(at: f), let r = StatusLineRecord.parse(o) else { continue }
            if now.timeIntervalSince(r.capturedAt) > 14 * 86400 { try? FileManager.default.removeItem(at: f); continue }
            out.append(r)
        }
        return out.sorted { $0.capturedAt > $1.capturedAt }
    }
}

/// Installs / uninstalls the status line helper into a Claude Code config directory's
/// settings.json. On by default (`ensureDefault`), switchable per directory in Settings. The
/// user's existing statusLine is preserved and chained; uninstall restores it exactly.
public struct StatusLineInstaller {
    public let paths: TokPulsePaths
    public let helperPath: String

    public init(paths: TokPulsePaths, helperPath: String) {
        self.paths = paths; self.helperPath = helperPath
    }

    public enum InstallState: Equatable, Sendable {
        case notInstalled
        case installed(chained: Bool)
        /// settings.json points at us but no chain record — repairable.
        case inconsistent
        /// We installed it, but another tool or the user has since replaced our command.
        /// The default-on policy leaves it alone (no tug-of-war); Settings can re-enable it.
        case replaced
    }

    public enum InstallError: Error, LocalizedError {
        case unreadableSettings(String)
        public var errorDescription: String? {
            switch self { case .unreadableSettings(let p): return "无法安全解析 \(p)（可能含注释或格式错误），未做任何修改。" }
        }
    }

    func settingsURL(_ configDir: URL) -> URL { configDir.appendingPathComponent("settings.json") }

    func isOurs(_ statusLine: [String: Any]?) -> Bool {
        guard let c = statusLine?["command"] as? String else { return false }
        return c.contains("tokpulse-statusline")
    }

    func command(for configDir: URL) -> String {
        "'\(helperPath.replacingOccurrences(of: "'", with: "'\\''"))' --config-dir '\(configDir.path.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    func loadChains() -> [String: Any] {
        (JSON.object(at: paths.statusLineChainFile)?["chains"] as? [String: Any]) ?? [:]
    }

    func saveChains(_ chains: [String: Any]) throws {
        try JSON.writeAtomically(["schema": "tokpulse.statusline-chain/1", "chains": chains], to: paths.statusLineChainFile)
    }

    public func state(configDir: URL) -> InstallState {
        let settings = JSON.object(at: settingsURL(configDir))
        let ours = isOurs(settings?["statusLine"] as? [String: Any])
        let chain = loadChains()[configDir.path] as? [String: Any]
        switch (ours, chain != nil) {
        case (true, true): return .installed(chained: chain?["original"] is [String: Any])
        case (false, false): return .notInstalled
        case (true, false): return .inconsistent
        case (false, true): return .replaced
        }
    }

    /// Our command is installed but points at a different helper path (the app was moved).
    public func needsPathUpdate(configDir: URL) -> Bool {
        guard let line = JSON.object(at: settingsURL(configDir))?["statusLine"] as? [String: Any], isOurs(line) else { return false }
        return (line["command"] as? String) != command(for: configDir)
    }

    /// A helper inside a translocated or mounted-image copy of the app disappears later.
    public var helperLooksStable: Bool {
        !helperPath.contains("/AppTranslocation/") && !helperPath.hasPrefix("/Volumes/")
    }

    /// Default-on policy: install into every existing config directory that was never set up and
    /// is not switched off by the user, and refresh a moved helper path. Directories whose command
    /// was replaced after we installed it (`.replaced`) are left alone. Returns errors per directory.
    @discardableResult
    public func ensureDefault(configDirs: [URL], optedOut: Set<String>) -> [String: String] {
        guard helperLooksStable else { return [:] }
        var errors: [String: String] = [:]
        for dir in configDirs where !optedOut.contains(dir.path) {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let st = state(configDir: dir)
            let install = st == .notInstalled || st == .inconsistent || (st != .replaced && needsPathUpdate(configDir: dir))
            guard install else { continue }
            do { try self.install(configDir: dir) } catch { errors[dir.path] = error.localizedDescription }
        }
        return errors
    }

    /// Enables the integration (default policy or the Settings switch).
    public func install(configDir: URL) throws {
        let url = settingsURL(configDir)
        var settings: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: url.path) {
            guard let s = JSON.object(at: url) else { throw InstallError.unreadableSettings(url.path) }
            settings = s
            // Full backup of the untouched file before the first modification.
            paths.ensureDirectories()
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            try? FileManager.default.copyItem(at: url, to: paths.backupsDir.appendingPathComponent("settings-\(Redact.hash(configDir.path))-\(stamp).json"))
        }
        let existing = settings["statusLine"] as? [String: Any]
        var chains = loadChains()
        if !isOurs(existing) || chains[configDir.path] == nil {
            // Fresh install, or our command without a chain record (repair: nothing to restore).
            var entry: [String: Any] = ["installedAt": Int(Date().timeIntervalSince1970)]
            if let existing, !isOurs(existing) { entry["original"] = existing }
            chains[configDir.path] = entry
            try saveChains(chains)
        }
        // Keep the user's padding / refreshInterval / other fields; only replace the command.
        var newLine = existing.flatMap { isOurs($0) ? $0 : $0 } ?? [:]
        newLine["type"] = "command"
        newLine["command"] = command(for: configDir)
        settings["statusLine"] = newLine
        try JSON.writeAtomically(settings, to: url, mode: 0o600)
    }

    /// Disables the integration and restores the original status line exactly.
    /// If the user has since replaced our command themselves, their settings are left untouched.
    public func uninstall(configDir: URL) throws {
        let url = settingsURL(configDir)
        var chains = loadChains()
        let entry = chains[configDir.path] as? [String: Any]
        if var settings = JSON.object(at: url), isOurs(settings["statusLine"] as? [String: Any]) {
            if let original = entry?["original"] as? [String: Any] {
                settings["statusLine"] = original
            } else {
                settings.removeValue(forKey: "statusLine")
            }
            try JSON.writeAtomically(settings, to: url, mode: 0o600)
        }
        chains.removeValue(forKey: configDir.path)
        try saveChains(chains)
    }
}
