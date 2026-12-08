import Foundation

/// Parsed `claude auth status` (JSON). Only non-secret fields are kept.
public struct ClaudeCLIStatus: Sendable, Equatable {
    public var loggedIn: Bool?
    public var authMethod: String?      // none | claude.ai | oauth_token | api_key | api_key_helper | third_party
    public var apiProvider: String?     // firstParty | bedrock | vertex | foundry | ...
    public var configDirectory: String?
    public var loginExpiresAt: Date?
    public var subscriptionType: String?
    public var maskedEmail: String?
    public var accountUuid: String?
    public var organizationUuid: String?

    public static func parse(_ data: Data) -> ClaudeCLIStatus? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return ClaudeCLIStatus(loggedIn: o.bool("loggedIn"), authMethod: o.str("authMethod"), apiProvider: o.str("apiProvider"),
                               configDirectory: o.str("configDirectory"), loginExpiresAt: DateParse.flexible(o["loginExpiresAt"]),
                               subscriptionType: o.str("subscriptionType"), maskedEmail: Redact.email(o.str("email")),
                               accountUuid: o.str("accountUuid"), organizationUuid: o.str("orgId"))
    }
}

/// Non-secret fields of `oauthAccount` in the Claude Code global state file.
public struct ClaudeOAuthAccount: Sendable, Equatable {
    public var accountUuid: String?
    public var organizationUuid: String?
    public var maskedEmail: String?
    public var organizationType: String?
    public var billingType: String?

    public static func load(_ url: URL) -> ClaudeOAuthAccount? {
        guard let o = JSON.object(at: url)?.dict("oauthAccount") else { return nil }
        return ClaudeOAuthAccount(accountUuid: o.str("accountUuid"), organizationUuid: o.str("organizationUuid"),
                                  maskedEmail: Redact.email(o.str("emailAddress")), organizationType: o.str("organizationType"),
                                  billingType: o.str("billingType"))
    }
}

/// Auth-relevant settings for one Claude Code config directory. Values of secrets are never
/// kept: only presence flags and the masked base-URL host.
public struct ClaudeSettingsEvidence: Sendable, Equatable {
    public var useBedrock = false, useVertex = false, useFoundry = false
    public var authToken = false, apiKey = false, oauthTokenEnv = false
    public var apiKeyHelper = false
    public var baseUrlHost: String?
    public var sources: [String] = []

    static let authKeys = ["ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_USE_BEDROCK",
                           "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_OAUTH_TOKEN"]

    mutating func apply(env: [String: String], source: String) {
        var touched = false
        if let v = env["CLAUDE_CODE_USE_BEDROCK"] { useBedrock = EnvTruthy.isTrue(v); touched = true }
        if let v = env["CLAUDE_CODE_USE_VERTEX"] { useVertex = EnvTruthy.isTrue(v); touched = true }
        if let v = env["CLAUDE_CODE_USE_FOUNDRY"] { useFoundry = EnvTruthy.isTrue(v); touched = true }
        if let v = env["ANTHROPIC_AUTH_TOKEN"] { authToken = !v.isEmpty; touched = true }
        if let v = env["ANTHROPIC_API_KEY"] { apiKey = !v.isEmpty; touched = true }
        if let v = env["CLAUDE_CODE_OAUTH_TOKEN"] { oauthTokenEnv = !v.isEmpty; touched = true }
        if let v = env["ANTHROPIC_BASE_URL"] { baseUrlHost = Redact.host(fromURL: v); touched = true }
        if touched { sources.append(source) }
    }

    public var customEndpoint: Bool { baseUrlHost.map { !ClaudeEndpoints.isOfficial(host: $0) } ?? false }

    static func env(of settings: [String: Any]?) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in settings?.dict("env") ?? [:] where authKeys.contains(k) {
            out[k] = (v as? String) ?? (v as? NSNumber)?.stringValue ?? ""
        }
        return out
    }
}

public struct ClaudeAuthInputs: Sendable {
    public var configDir: String
    public var cli: ClaudeCLIStatus?
    public var cliAvailable: Bool
    public var settings: ClaudeSettingsEvidence
    public var account: ClaudeOAuthAccount?
    public var projectOverrides: [String]
    public var skippedProtectedProjects: Int = 0
    public var shellOverrides: [String]
    public var sessions: [StatusLineRecord]
    public var now: Date

    public init(configDir: String, cli: ClaudeCLIStatus?, cliAvailable: Bool, settings: ClaudeSettingsEvidence,
                account: ClaudeOAuthAccount?, projectOverrides: [String] = [], shellOverrides: [String] = [],
                sessions: [StatusLineRecord] = [], now: Date = Date()) {
        self.configDir = configDir; self.cli = cli; self.cliAvailable = cliAvailable; self.settings = settings
        self.account = account; self.projectOverrides = projectOverrides; self.shellOverrides = shellOverrides
        self.sessions = sessions; self.now = now
    }
}

public struct ClaudeAuthResult: Sendable, Equatable {
    public var state: AuthState
    /// Only set when the effective mode involves the official subscription.
    public var identity: AccountIdentity?
    /// Local login record (non-secret ids) regardless of mode. Never used to show quota for
    /// this client; only to label a Claude Desktop account whose UUID reliably matches.
    public var recordIdentity: AccountIdentity? = nil
    public var identityWarning: String? = nil
}

/// Pure decision logic — see AUTH_DETECTION.md for the full table. Unit-tested.
public enum ClaudeAuthResolver {
    /// Sessions older than this no longer describe "what is running now".
    public static let activeSessionWindow: TimeInterval = 6 * 3600

    public static func resolve(_ i: ClaudeAuthInputs) -> ClaudeAuthResult {
        var ev: [AuthEvidence] = []
        var notes: [String] = []
        let s = i.settings
        if !s.sources.isEmpty { ev.append(.init("settings", "认证相关配置来自: \(s.sources.joined(separator: ", "))")) }
        if let c = i.cli {
            ev.append(.init("claude auth status", "authMethod=\(c.authMethod ?? "?") apiProvider=\(c.apiProvider ?? "?") loggedIn=\(c.loggedIn.map(String.init) ?? "?")"))
        } else {
            ev.append(.init("claude auth status", i.cliAvailable ? "调用失败或超时" : "未找到 claude 可执行文件"))
        }

        // 1. Static (configured) mode, following Claude Code's documented precedence.
        var mode: AuthMode
        var host: String? = nil
        var cloud: String? = nil
        let custom = s.customEndpoint
        if s.useBedrock || s.useVertex || s.useFoundry {
            mode = .cloudProvider
            cloud = s.useBedrock ? "Amazon Bedrock" : s.useVertex ? "Google Vertex AI" : "Microsoft Foundry"
        } else if let p = i.cli?.apiProvider, p != "firstParty", !p.isEmpty {
            mode = .cloudProvider; cloud = p
        } else if s.authToken || s.apiKey || s.apiKeyHelper {
            mode = custom ? .thirdPartyApi : .officialApiKey
            host = s.baseUrlHost
            if s.apiKey && !s.authToken { notes.append("ANTHROPIC_API_KEY 仅在用户于交互模式中批准后生效") }
        } else if custom {
            mode = .thirdPartyApi; host = s.baseUrlHost
        } else if let c = i.cli {
            switch c.authMethod {
            case "claude.ai": mode = .officialSubscription
            case "oauth_token": mode = .officialSubscription   // CLAUDE_CODE_OAUTH_TOKEN (setup-token)
            case "api_key", "api_key_helper": mode = .officialApiKey
            case "third_party": mode = .cloudProvider; cloud = c.apiProvider
            case "none": mode = .loggedOut
            default: mode = c.loggedIn == false ? .loggedOut : .unknown
            }
            if mode == .officialSubscription, let exp = c.loginExpiresAt, exp < i.now { mode = .expired }
            if c.loggedIn == false, mode == .officialSubscription { mode = .loggedOut }
        } else {
            // No CLI: a login record alone is NOT proof of the active auth mode.
            mode = .unknown
            if i.account != nil { notes.append("检测到官方登录记录，但无法通过 claude auth status 确认其是否生效") }
        }
        var confidence: AuthConfidence = i.cli != nil || !s.sources.isEmpty ? .configured : .weak

        // 2. Live sessions (status line helper) are ground truth for themselves.
        let live = i.sessions.filter { $0.configDir == i.configDir && i.now.timeIntervalSince($0.capturedAt) < activeSessionWindow }
        let observed = live.compactMap { $0.observedMode }
        let observedModes = Set(observed.map(\.mode))
        if !observedModes.isEmpty {
            ev.append(.init("状态栏会话", "\(live.count) 个活跃会话: " + observedModes.map(\.label).sorted().joined(separator: " / ")))
            if observedModes.count > 1 {
                mode = .mixedMode; confidence = .observed
                notes.append("不同终端/项目中的 Claude Code 会话正在使用不同的认证方式")
            } else if let only = observed.first {
                if only.mode == mode || [.unknown, .loggedOut].contains(mode) {
                    mode = only.mode; confidence = .observed
                    host = host ?? only.host; cloud = cloud ?? only.cloud
                } else {
                    let configuredLabel = modeLabel(mode: mode, cloud: cloud)
                    mode = .mixedMode; confidence = .observed
                    notes.append("配置文件显示为「\(configuredLabel)」，但正在运行的会话使用「\(only.mode.label)」")
                }
            }
        }

        // 3. Things that can make other sessions differ from what we computed.
        if !i.projectOverrides.isEmpty {
            ev.append(.init("项目配置", "\(i.projectOverrides.count) 个项目覆盖了认证配置"))
            if mode == .officialSubscription {
                mode = .mixedMode
                notes.append("\(i.projectOverrides.count) 个项目的 .claude/settings 覆盖了认证方式，在这些目录中启动的会话不使用官方订阅")
            }
        }
        if i.skippedProtectedProjects > 0 {
            ev.append(.init("项目配置", "\(i.skippedProtectedProjects) 个项目位于桌面/文稿/下载等受保护目录，未检查（可在设置中开启）"))
        }
        let authShell = i.shellOverrides.filter { $0 != "CLAUDE_CONFIG_DIR" }
        if !authShell.isEmpty {
            ev.append(.init("shell 配置", "终端配置文件中设置了: \(authShell.joined(separator: ", "))"))
            if mode == .officialSubscription && confidence != .observed {
                mode = .mixedMode
                notes.append("终端环境变量可能覆盖官方订阅；从终端启动的会话实际认证方式无法从桌面端确认")
            }
        }

        let state = AuthState(client: .claudeCode, mode: mode, confidence: confidence, endpointHost: host,
                              cloudProvider: cloud, configDirectory: i.configDir, evidence: ev, notes: notes, detectedAt: i.now)

        // Identity only when the official subscription is (at least partly) in use.
        let record = i.account.map {
            AccountIdentity(accountUuid: $0.accountUuid, organizationUuid: $0.organizationUuid,
                            maskedEmail: $0.maskedEmail, planLabel: Redact.planLabel($0.organizationType))
        }
        var identity: AccountIdentity? = nil
        var identityWarning: String? = nil
        let officialInvolved = mode == .officialSubscription || mode == .expired ||
            (mode == .mixedMode && (observedModes.contains(.officialSubscription) || i.cli?.authMethod == "claude.ai"))
        if officialInvolved {
            // A stored oauthAccount can outlive a login switch. In particular, the CLI may
            // report the current Team subscription but echo an old Pro profile's email/org.
            // Never fill the Code identity from that historical record (Desktop may use it).
            if let cli = i.cli, cli.authMethod == "claude.ai" {
                let plan = Redact.planLabel(cli.subscriptionType)
                let storedPlan = Redact.planLabel(i.account?.organizationType)
                let planConflict = plan != nil && storedPlan != nil &&
                    plan?.split(separator: " ").first != storedPlan?.split(separator: " ").first
                let echoesOldProfile = i.account != nil &&
                    (cli.organizationUuid == nil || cli.organizationUuid?.lowercased() == i.account?.organizationUuid?.lowercased()) &&
                    (cli.maskedEmail == nil || cli.maskedEmail == i.account?.maskedEmail)
                if planConflict && echoesOldProfile {
                    identity = AccountIdentity(planLabel: plan)
                    identityWarning = "Claude Code 的当前套餐与本地账号资料不一致，已隐藏旧邮箱。额度随 Code 回复同步。"
                } else {
                    identity = AccountIdentity(accountUuid: cli.accountUuid, organizationUuid: cli.organizationUuid,
                                               maskedEmail: cli.maskedEmail, planLabel: plan)
                }
            } else {
                identity = AccountIdentity()
                identityWarning = "已收到订阅额度，但当前会话的账号身份尚未确认。"
            }
        }
        return ClaudeAuthResult(state: state, identity: identity, recordIdentity: record, identityWarning: identityWarning)
    }

    static func modeLabel(mode: AuthMode, cloud: String?) -> String {
        mode == .cloudProvider ? (cloud ?? mode.label) : mode.label
    }
}

/// Gathers inputs from disk / CLI. Side-effect free apart from running `claude auth status`.
public struct ClaudeAuthCollector {
    public let paths: TokPulsePaths
    public var claudeExecutable: String?

    public init(paths: TokPulsePaths, claudeExecutable: String?) {
        self.paths = paths; self.claudeExecutable = claudeExecutable
    }

    /// Config directories worth checking: default, $CLAUDE_CONFIG_DIR, shell aliases, status line captures.
    public func configDirectories(sessions: [StatusLineRecord], shell: ShellProfileScan) -> [URL] {
        var dirs = [paths.defaultClaudeConfigDir]
        if let e = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !e.isEmpty {
            dirs.append(URL(fileURLWithPath: (e as NSString).expandingTildeInPath))
        }
        dirs += shell.configDirs.map { URL(fileURLWithPath: $0) }
        dirs += sessions.map { URL(fileURLWithPath: $0.configDir) }
        var seen = Set<String>()
        return dirs.filter { FileManager.default.fileExists(atPath: $0.path) && seen.insert($0.standardizedFileURL.path).inserted }
    }

    public func runCLI(configDir: URL) -> ClaudeCLIStatus? {
        guard let exe = claudeExecutable else { return nil }
        let env = inspectionEnvironment(ProcessInfo.processInfo.environment, configDir: configDir)
        // Run from a neutral directory so a project's .claude/settings.json does not leak in.
        guard let out = ProcessRunner.run(exe, ["auth", "status"], env: env, cwd: paths.appSupport, timeout: 6) else { return nil }
        return ClaudeCLIStatus.parse(out.stdout)
    }

    /// The monitor's launcher environment does not describe a user's Claude terminal.
    /// Let the CLI load this directory's own settings; actual terminal overrides are observed
    /// inside the status line helper, where they really apply.
    func inspectionEnvironment(_ inherited: [String: String], configDir: URL) -> [String: String] {
        var env = inherited
        for key in ClaudeSettingsEvidence.authKeys + [
            "CLAUDE_CODE_ACCOUNT_UUID", "CLAUDE_CODE_ORGANIZATION_UUID", "CLAUDE_CODE_USER_EMAIL",
            "CLAUDE_CODE_SUBSCRIPTION_TYPE", "CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR",
            "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR", "CLAUDE_CODE_SESSION_ACCESS_TOKEN",
            "CLAUDE_BG_AUTH_SNAPSHOT_PATH"
        ] { env.removeValue(forKey: key) }
        if configDir.standardizedFileURL.path != paths.defaultClaudeConfigDir.standardizedFileURL.path {
            env["CLAUDE_CONFIG_DIR"] = configDir.path
        } else {
            env.removeValue(forKey: "CLAUDE_CONFIG_DIR")
        }
        return env
    }

    public func settingsEvidence(configDir: URL) -> ClaudeSettingsEvidence {
        var e = ClaudeSettingsEvidence()
        // Low → high precedence, excluding the monitor's unrelated launcher environment.
        let user = JSON.object(at: configDir.appendingPathComponent("settings.json"))
        e.apply(env: ClaudeSettingsEvidence.env(of: user), source: "用户配置")
        if user?["apiKeyHelper"] != nil { e.apiKeyHelper = true; e.sources.append("用户配置 apiKeyHelper") }
        let managed = JSON.object(at: TokPulsePaths.managedClaudeSettings)
        e.apply(env: ClaudeSettingsEvidence.env(of: managed), source: "企业托管配置")
        if managed?["apiKeyHelper"] != nil { e.apiKeyHelper = true; e.sources.append("企业托管配置 apiKeyHelper") }
        return e
    }

    /// Projects whose .claude/settings(.local).json override auth. Returns hashed project ids.
    /// Projects inside privacy-protected folders (Desktop / Documents / Downloads / iCloud) are
    /// skipped unless `includeProtected` — reading them would trigger a macOS privacy prompt.
    public func projectOverrides(configDir: URL, includeProtected: Bool = false) -> (overrides: [String], skipped: Int) {
        let state = JSON.object(at: paths.claudeGlobalState(for: configDir))
        guard let projects = state?.dict("projects") else { return ([], 0) }
        let protected = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents"].map { paths.home.appendingPathComponent($0).path + "/" }
        var out: [String] = []
        var skipped = 0
        for path in projects.keys.prefix(500) {
            if !includeProtected, protected.contains(where: { (path + "/").hasPrefix($0) }) { skipped += 1; continue }
            for f in [".claude/settings.json", ".claude/settings.local.json"] {
                let url = URL(fileURLWithPath: path).appendingPathComponent(f)
                guard let o = JSON.object(at: url) else { continue }
                if !ClaudeSettingsEvidence.env(of: o).isEmpty || o["apiKeyHelper"] != nil {
                    out.append(Redact.hash(path)); break
                }
            }
        }
        return (out, skipped)
    }
}

/// Scans shell startup files for auth-related exports and CLAUDE_CONFIG_DIR aliases.
/// Read-only text scan; nothing is executed.
public struct ShellProfileScan: Sendable, Equatable {
    public var overriddenVars: [String] = []
    public var configDirs: [String] = []

    public static func scan(home: URL) -> ShellProfileScan {
        var r = ShellProfileScan()
        let files = [".zshrc", ".zprofile", ".zshenv", ".bashrc", ".bash_profile", ".profile", ".config/fish/config.fish"]
        let names = ClaudeSettingsEvidence.authKeys + ["CLAUDE_CONFIG_DIR"]
        var vars = Set<String>()
        for f in files {
            guard let text = try? String(contentsOf: home.appendingPathComponent(f), encoding: .utf8) else { continue }
            for raw in text.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("#") { continue }
                for n in names where line.contains(n) {
                    // export NAME=, set -gx NAME, NAME=value cmd
                    if line.range(of: "(^|[\\s;'\"])\(n)(=|\\s)", options: .regularExpression) != nil { vars.insert(n) }
                }
                if let m = line.range(of: #"CLAUDE_CONFIG_DIR=["']?([^"'\s]+)"#, options: .regularExpression) {
                    var v = String(line[m]).replacingOccurrences(of: "CLAUDE_CONFIG_DIR=", with: "")
                    v = v.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    if v.hasPrefix("~") { v = home.path + v.dropFirst() }
                    v = v.replacingOccurrences(of: "$HOME", with: home.path)
                    if !v.contains("$") { r.configDirs.append(v) }
                }
            }
        }
        r.overriddenVars = vars.sorted()
        return r
    }
}
