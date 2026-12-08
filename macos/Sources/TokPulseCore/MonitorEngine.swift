import Foundation
import Observation

public struct AppSettings: Codable, Equatable, Sendable {
    public var healthUsesTightestWindow = true
    public var warningBelowPercent: Double = 30
    public var criticalBelowPercent: Double = 10
    /// Query `codex app-server` for live Codex quota (only when ChatGPT login is in effect).
    public var codexLiveQuery = true
    public var hoverOpenDelayMs = 180
    public var hoverCloseDelayMs = 350
    public var selectedFamily: ProviderFamily = .claude
    public var selectedClaudeAccountId: String?
    /// Also inspect project settings inside Desktop/Documents/Downloads (triggers a one-time macOS privacy prompt).
    public var scanProtectedProjectFolders = false
    /// Show today's total tokens (e.g. "13.1M") next to the menu bar logo.
    public var menuBarShowsTokens = true
    /// Background refresh for supported active queries (Codex app-server) and local file checks.
    /// 0 = manual only. Claude Code quota is push-based (status line) and needs no polling.
    public var refreshIntervalMinutes = 5
    /// System notification when a reliable quota window turns amber / red.
    public var lowQuotaNotifications = true
    /// Claude Code config directories where the user switched the status line integration off.
    /// Everywhere else it is installed automatically (default on).
    public var statusLineOptOut: [String] = []
    public init() {}

    public static let refreshChoices = [0, 2, 5, 15, 30]

    public init(from decoder: Decoder) throws {   // tolerate settings files written by older versions
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings()
        healthUsesTightestWindow = (try? c.decode(Bool.self, forKey: .healthUsesTightestWindow)) ?? d.healthUsesTightestWindow
        warningBelowPercent = (try? c.decode(Double.self, forKey: .warningBelowPercent)) ?? d.warningBelowPercent
        criticalBelowPercent = (try? c.decode(Double.self, forKey: .criticalBelowPercent)) ?? d.criticalBelowPercent
        codexLiveQuery = (try? c.decode(Bool.self, forKey: .codexLiveQuery)) ?? d.codexLiveQuery
        hoverOpenDelayMs = (try? c.decode(Int.self, forKey: .hoverOpenDelayMs)) ?? d.hoverOpenDelayMs
        hoverCloseDelayMs = (try? c.decode(Int.self, forKey: .hoverCloseDelayMs)) ?? d.hoverCloseDelayMs
        selectedFamily = (try? c.decode(ProviderFamily.self, forKey: .selectedFamily)) ?? d.selectedFamily
        selectedClaudeAccountId = try? c.decode(String.self, forKey: .selectedClaudeAccountId)
        scanProtectedProjectFolders = (try? c.decode(Bool.self, forKey: .scanProtectedProjectFolders)) ?? d.scanProtectedProjectFolders
        menuBarShowsTokens = (try? c.decode(Bool.self, forKey: .menuBarShowsTokens)) ?? d.menuBarShowsTokens
        refreshIntervalMinutes = (try? c.decode(Int.self, forKey: .refreshIntervalMinutes)) ?? d.refreshIntervalMinutes
        lowQuotaNotifications = (try? c.decode(Bool.self, forKey: .lowQuotaNotifications)) ?? d.lowQuotaNotifications
        statusLineOptOut = (try? c.decode([String].self, forKey: .statusLineOptOut)) ?? d.statusLineOptOut
    }

    public static func load(_ url: URL) -> AppSettings {
        guard let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(AppSettings.self, from: d) else { return AppSettings() }
        return s
    }
    public func save(_ url: URL) {
        if let d = try? JSONEncoder().encode(self) { try? JSON.writeAtomically(d, to: url) }
    }
}

/// All detection / ingestion / scheduling logic. Every method runs on `queue`.
public final class EngineWorker: @unchecked Sendable {
    public let paths: TokPulsePaths
    public let helperPath: String?
    public let queue = DispatchQueue(label: "tokpulse.engine", qos: .utility)
    private let pricing = PricingTable.bundled
    private var store: UsageStore?
    private var ingestor: UsageIngestor?
    private var watcher: FileWatcher?
    private var timer: DispatchSourceTimer?
    private var timerSuspended = false

    // queue-confined state
    var settings = AppSettings()
    var online = true
    var initialScanDone = false
    var onSnapshot: ((MonitorSnapshot) -> Void)?
    var onError: ((String) -> Void)?
    var onAlerts: (([QuotaAlert]) -> Void)?
    private var lastDesktopSeeded: Date?
    private var alertState: [String: String] = [:]
    private var timerMinutes = 0
    private(set) var claudeResults: [(ClaudeAuthResult, URL)] = []
    private var claudeInputs: [(ClaudeAuthInputs, URL)] = []
    private var codexAccount: CodexAppServer.Account?
    private var codexLiveWindows: [QuotaWindow] = []
    private var codexLiveAt: Date?
    private var codexBackoffUntil: Date?
    private var codexFailures = 0
    private var lastAuthRunAt: Date?
    private var pendingChanged: Set<String> = []
    private var ingestScheduled = false
    private var authScheduled = false
    private var recomputeScheduled = false
    private var fileStamps: [String: Date] = [:]
    private var claudeExe: String?
    private var codexExe: String?
    /// Only the menu-bar app applies the default-on status line policy (not the CLI).
    private var autoInstallStatusLine = false
    private(set) var statusLineErrors: [String: String] = [:]

    public init(paths: TokPulsePaths, helperPath: String?) {
        self.paths = paths; self.helperPath = helperPath
    }

    // MARK: lifecycle

    /// Synchronous setup + first snapshot (used by the CLI and by `start`).
    @discardableResult
    public func bootstrap(dbURL: URL? = nil) -> MonitorSnapshot {
        claudeExe = ProcessRunner.locate("claude", home: paths.home)
        codexExe = ProcessRunner.locate("codex", home: paths.home)
        do {
            let s = try UsageStore(url: dbURL ?? paths.databaseFile)
            store = s
            ingestor = UsageIngestor(store: s, pricing: pricing)
        } catch {
            onError?("无法打开本地统计数据库: \(error)")
        }
        detectAuth(force: true)
        recompute()                                  // auth + quota visible before the long first scan
        _ = ingestor?.scan(roots: currentRoots())    // incremental after the first run
        initialScanDone = true
        if settings.codexLiveQuery { refreshCodexLive(force: false) }
        return recompute()
    }

    func start() {
        queue.async { [self] in
            autoInstallStatusLine = true
            bootstrap()
            startWatching()
            startTimer()
        }
    }

    func pause() { queue.async { [self] in if let t = timer, !timerSuspended { t.suspend(); timerSuspended = true } } }

    func resume() {
        queue.async { [self] in
            if let t = timer, timerSuspended { t.resume(); timerSuspended = false }
            queue.asyncAfter(deadline: .now() + 3) { [self] in   // let network / disks settle after wake
                detectAuth(force: true)
                _ = ingestor?.scan(roots: currentRoots())
                refreshCodexLive(force: false)
                recompute()
            }
        }
    }

    func panelWillOpen() {
        queue.async { [self] in
            checkPolledFiles()
            if lastAuthRunAt.map({ Date().timeIntervalSince($0) >= 60 }) ?? true { detectAuth(force: false) }
            if let at = codexLiveAt, Date().timeIntervalSince(at) < min(liveTTL, 300) { recompute(); return }
            if settings.refreshIntervalMinutes <= 0 { recompute(); return }   // manual: only the refresh button queries
            refreshCodexLive(force: false)
            recompute()
        }
    }

    func panelDidClose() { queue.async { [self] in store?.shrinkMemory() } }

    func manualRefresh(completion: @escaping () -> Void) {
        queue.async { [self] in
            detectAuth(force: true)
            _ = ingestor?.scan(roots: currentRoots())
            refreshCodexLive(force: true)
            recompute()
            completion()
        }
    }

    func scheduleRecompute() {
        queue.async { [self] in
            guard !recomputeScheduled else { return }
            recomputeScheduled = true
            queue.asyncAfter(deadline: .now() + 0.2) { [self] in recomputeScheduled = false; recompute() }
        }
    }

    // MARK: watching & timers

    private func startWatching() {
        let w = FileWatcher { [weak self] changed in self?.handle(changed: changed) }
        var watchPaths = [paths.statusLineDir.path, codexHome.path]
        watchPaths += configDirs.map(\.path)
        w.start(paths: watchPaths)
        watcher = w
    }

    var configDirs: [URL] { claudeResults.isEmpty ? [paths.defaultClaudeConfigDir] : claudeResults.map(\.1) }

    /// Background heartbeat at the user's interval (manual → 15 min, local file checks only),
    /// with 20 % leeway so the OS can coalesce wake-ups.
    private func startTimer() {
        timer?.cancel(); timerSuspended = false
        let manual = settings.refreshIntervalMinutes <= 0
        let minutes = manual ? 15 : settings.refreshIntervalMinutes
        timerMinutes = settings.refreshIntervalMinutes
        let t = DispatchSource.makeTimerSource(queue: queue)
        let secs = Double(minutes * 60)
        t.schedule(deadline: .now() + secs, repeating: secs, leeway: .seconds(Int(secs * 0.2)))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.checkPolledFiles()
            self.detectAuth(force: false)
            if !manual && self.settings.codexLiveQuery { self.refreshCodexLive(force: false) }
            self.recompute()
        }
        t.resume()
        timer = t
    }

    /// Called on the queue after settings change.
    func settingsChanged() {
        if timer != nil && timerMinutes != settings.refreshIntervalMinutes { startTimer() }
        scheduleRecompute()
    }

    private var liveTTL: TimeInterval { settings.refreshIntervalMinutes <= 0 ? .infinity : TimeInterval(settings.refreshIntervalMinutes * 60) }

    private func handle(changed: [String]) {
        queue.async { [self] in
            var authRelevant = false, statusLine = false
            for p in changed {
                if p.hasSuffix(".jsonl") { pendingChanged.insert(p); continue }
                if p.hasPrefix(paths.statusLineDir.path) { statusLine = true; continue }
                let name = (p as NSString).lastPathComponent
                if ["settings.json", "settings.local.json", ".credentials.json", "auth.json", "config.toml", ".claude.json"].contains(name) {
                    authRelevant = true
                }
            }
            if !pendingChanged.isEmpty && !ingestScheduled {
                ingestScheduled = true
                queue.asyncAfter(deadline: .now() + 1.5) { [self] in
                    ingestScheduled = false
                    let changedNow = Array(pendingChanged); pendingChanged.removeAll()
                    _ = ingestor?.ingest(changed: changedNow, roots: currentRoots())
                    recompute()
                }
            }
            if authRelevant { scheduleAuth() } else if statusLine {
                let dirs = Set(configDirs.map(\.path))
                if StatusLineReader(dir: paths.statusLineDir).records().contains(where: { !dirs.contains($0.configDir) }) {
                    scheduleAuth()
                } else { scheduleRecompute() }
            }
        }
    }

    /// A few single files outside the watched trees (Desktop state, ~/.claude.json, managed
    /// settings), compared by mtime on panel open and on the heartbeat — a handful of stat calls.
    private func checkPolledFiles() {
        let files = configDirs.map { paths.claudeGlobalState(for: $0) } + [
                     paths.claudeDesktopDir.appendingPathComponent("config.json"),
                     paths.claudeDesktopDir.appendingPathComponent("plan-usage-history.json"),
                     TokPulsePaths.managedClaudeSettings]
        var changed = false
        for f in files {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if fileStamps[f.path] != m { if fileStamps[f.path] != nil { changed = true }; fileStamps[f.path] = m }
        }
        if changed { detectAuth(force: false); recompute() }
    }

    private func scheduleAuth() {
        guard !authScheduled else { return }
        authScheduled = true
        queue.asyncAfter(deadline: .now() + 2) { [self] in
            authScheduled = false
            detectAuth(force: false)
            recompute()
        }
    }

    // MARK: detection

    private func currentRoots() -> [UsageIngestor.Root] {
        UsageIngestor.defaultRoots(paths: paths, claudeConfigDirs: configDirs, codexHome: codexHome)
    }

    var codexHome: URL {
        if let h = ProcessInfo.processInfo.environment["CODEX_HOME"], !h.isEmpty { return URL(fileURLWithPath: h) }
        return paths.defaultCodexHome
    }

    /// Runs `claude auth status` (≈0.2 s) per config dir. Throttled to once per 10 s unless forced.
    private func detectAuth(force: Bool) {
        if !force, let last = lastAuthRunAt, Date().timeIntervalSince(last) < 10 { return }
        lastAuthRunAt = Date()
        let collector = ClaudeAuthCollector(paths: paths, claudeExecutable: claudeExe)
        let sessions = StatusLineReader(dir: paths.statusLineDir).records()
        let shell = ShellProfileScan.scan(home: paths.home)
        var inputsByDir: [(ClaudeAuthInputs, URL)] = []
        for dir in collector.configDirectories(sessions: sessions, shell: shell) {
            let proj = collector.projectOverrides(configDir: dir, includeProtected: settings.scanProtectedProjectFolders)
            var inputs = ClaudeAuthInputs(
                configDir: dir.path, cli: collector.runCLI(configDir: dir), cliAvailable: claudeExe != nil,
                settings: collector.settingsEvidence(configDir: dir),
                account: ClaudeOAuthAccount.load(paths.claudeGlobalState(for: dir)),
                projectOverrides: proj.overrides,
                shellOverrides: shell.overriddenVars, sessions: sessions)
            inputs.skippedProtectedProjects = proj.skipped
            inputsByDir.append((inputs, dir))
        }
        claudeInputs = inputsByDir
        claudeResults = inputsByDir.map { (ClaudeAuthResolver.resolve($0.0), $0.1) }
        ensureStatusLines()
    }

    /// Default-on status line integration for every detected Claude Code config directory.
    /// Idempotent: once installed this is a few stat/read calls and writes nothing.
    private func ensureStatusLines() {
        guard autoInstallStatusLine, let helperPath else { return }
        statusLineErrors = StatusLineInstaller(paths: paths, helperPath: helperPath)
            .ensureDefault(configDirs: configDirs, optedOut: Set(settings.statusLineOptOut))
    }

    /// Codex live quota via `codex app-server`: only when ChatGPT auth may be in effect, never in
    /// API mode, never offline, 5-minute cache, exponential back-off (max 30 min) after failures.
    private func refreshCodexLive(force: Bool) {
        let inputs = CodexAuthInputs.collect(codexHome: codexHome)
        guard settings.codexLiveQuery, inputs.mayBeChatGPT, let exe = codexExe else {
            codexAccount = nil; codexLiveWindows = []; return
        }
        guard online else { return }
        if let until = codexBackoffUntil, Date() < until { return }
        if !force, let at = codexLiveAt, Date().timeIntervalSince(at) < liveTTL { return }
        let r = CodexAppServer.query(executable: exe, codexHome: codexHome, includeRateLimits: true)
        if let r { codexAccount = r.account }
        if let r, r.rateLimitError == nil, !r.windows.isEmpty {
            codexLiveWindows = r.windows; codexLiveAt = Date(); codexFailures = 0; codexBackoffUntil = nil
        } else {
            codexFailures += 1
            codexBackoffUntil = Date().addingTimeInterval(min(1800, 60 * pow(2, Double(codexFailures))))
        }
    }

    // MARK: snapshot

    @discardableResult
    func recompute() -> MonitorSnapshot {
        let now = Date()
        let sessions = StatusLineReader(dir: paths.statusLineDir).records(now: now)
        let desktop = ClaudeDesktopSnapshot.read(paths: paths)
        let query = store.map { UsageQuery(store: $0, pricing: pricing) }

        // Claude: live status line captures are re-applied on every recompute (no CLI run).
        var claudeAuth: [AuthState] = []
        var codeInputs: [(result: ClaudeAuthResult, captures: [StatusLineRecord])] = []
        // Re-run the complete pure resolver. A new official capture must update identity as
        // well as mode immediately, without waiting for another CLI invocation or restart.
        claudeResults = claudeInputs.map { saved, dir in
            var inputs = saved
            inputs.sessions = sessions; inputs.now = now
            return (ClaudeAuthResolver.resolve(inputs), dir)
        }
        for (res, _) in claudeResults {
            claudeAuth.append(res.state)
            codeInputs.append((res, sessions))
        }
        if let d = desktop.authState { claudeAuth.append(d) }
        var claudeAccounts = QuotaAggregator.claudeAccounts(code: codeInputs, desktop: desktop, now: now)
        var claudeApi: ApiModeInfo? = nil
        if let p = claudeResults.first?.0.state, p.mode.isApiMode {
            claudeApi = ApiModeInfo(client: .claudeCode, mode: p.mode,
                                    label: p.mode == .cloudProvider ? (p.cloudProvider ?? p.mode.label) : p.mode.label,
                                    endpointHost: p.endpointHost)
        }
        var claudeNotes: [String] = []
        if claudeExe == nil { claudeNotes.append("未找到 claude 命令，认证状态仅能部分确认") }
        if !initialScanDone { claudeNotes.append("正在建立本地用量索引…") }
        var claude = FamilySnapshot(family: .claude, auth: claudeAuth, accounts: claudeAccounts, apiMode: claudeApi,
                                    usage: query?.summary(family: .claude, now: now) ?? UsageSummary(family: .claude),
                                    dataNotes: claudeNotes)

        // Codex
        let recent = CodexAuthResolver.recentSessions(codexHome: codexHome)
        let cInputs = CodexAuthInputs.collect(codexHome: codexHome, appServer: codexAccount, recentSessionProviders: recent.providers)
        var (cState, cIdentity) = CodexAuthResolver.resolve(cInputs)
        cState.detectedAt = now
        var codexAuth = [cState]
        let desktopPresent = recent.desktopSeen || FileManager.default.fileExists(atPath: "/Applications/Codex.app")
        if desktopPresent {
            var d = cState; d.client = .codexDesktop
            d.notes.append("Codex Desktop 与 Codex CLI 共用 \(codexHome.path)，认证与额度相同")
            codexAuth.append(d)
        }
        var codexAccounts: [AccountQuota] = []
        var codexApi: ApiModeInfo? = nil
        var codexNotes: [String] = []
        if cState.mode.carriesSubscriptionQuota || cState.mode == .mixedMode {
            var windows = codexLiveWindows
            if let logRL = ingestor?.latestCodexRateLimits {
                windows = QuotaAggregator.mergeWindows(windows, logRL.windows)
                if cIdentity?.planLabel == nil, let p = Redact.planLabel(logRL.planType) {
                    cIdentity = cIdentity ?? AccountIdentity(); cIdentity?.planLabel = p
                }
            }
            let clients: [ClientKind] = desktopPresent ? [.codexCLI, .codexDesktop] : [.codexCLI]
            codexAccounts = [AccountQuota(id: "codex:\(Redact.hash(codexHome.path))", family: .codex,
                                          identity: cIdentity ?? AccountIdentity(), clients: clients, windows: windows,
                                          updatedAt: windows.map(\.observedAt).max(),
                                          notes: windows.isEmpty ? ["暂未获取到 Codex 额度数据"] : [])]
        } else if cState.mode.isApiMode {
            codexApi = ApiModeInfo(client: .codexCLI, mode: cState.mode, label: cState.mode.label, endpointHost: cState.endpointHost)
        }
        if codexExe == nil { codexNotes.append("未找到 codex 命令") }
        var codex = FamilySnapshot(family: .codex, auth: codexAuth, accounts: codexAccounts, apiMode: codexApi,
                                   usage: query?.summary(family: .codex, now: now) ?? UsageSummary(family: .codex),
                                   dataNotes: codexNotes)

        // History + forecasts. Claude Desktop's own local samples seed the history once per new sample.
        var seed: [UsageStore.QuotaSample] = []
        if let id = desktop.accountId, let newest = desktop.latestSample?.at, newest != lastDesktopSeeded {
            seed = desktop.historySamples(accountId: id).filter { lastDesktopSeeded == nil || $0.at > lastDesktopSeeded! }
            lastDesktopSeeded = newest
        }
        claudeAccounts = QuotaForecaster.enrich(claudeAccounts, store: store, extraSamples: seed, now: now)
        codexAccounts = QuotaForecaster.enrich(codexAccounts, store: store, now: now)
        claude.accounts = claudeAccounts
        codex.accounts = codexAccounts
        if settings.lowQuotaNotifications {
            if alertState.isEmpty, let d = try? Data(contentsOf: paths.appSupport.appendingPathComponent("alert-state.json")),
               let st = try? JSONDecoder().decode([String: String].self, from: d) { alertState = st }
            let plan = QuotaAlertPlanner.plan(accounts: claudeAccounts + codexAccounts, previous: alertState, now: now,
                                              warningBelow: settings.warningBelowPercent, criticalBelow: settings.criticalBelowPercent)
            if plan.state != alertState {
                alertState = plan.state
                if let d = try? JSONEncoder().encode(alertState) { try? JSON.writeAtomically(d, to: paths.appSupport.appendingPathComponent("alert-state.json")) }
            }
            if !plan.alerts.isEmpty { onAlerts?(plan.alerts) }
        }

        let (level, reason) = QuotaAggregator.health(accounts: claudeAccounts + codexAccounts, tightest: settings.healthUsesTightestWindow,
                                                     now: now, warningBelow: settings.warningBelowPercent,
                                                     criticalBelow: settings.criticalBelowPercent)
        var installed: [String] = []
        if let helperPath {
            let inst = StatusLineInstaller(paths: paths, helperPath: helperPath)
            installed = configDirs.filter { if case .installed = inst.state(configDir: $0) { return true }; return false }.map(\.path)
        }
        let snap = MonitorSnapshot(generatedAt: now, claude: claude, codex: codex, health: level, healthReason: reason,
                                   statusLine: StatusLineSummary(installedConfigDirs: installed, lastCaptureAt: sessions.first?.capturedAt,
                                                                 helperAvailable: helperPath != nil))
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(snap) { try? JSON.writeAtomically(d, to: paths.quotaCacheFile) }
        onSnapshot?(snap)
        return snap
    }

    func range(family: ProviderFamily, from: Date, to: Date, granularity: UsageGranularity) -> RangeReport? {
        guard let store else { return nil }
        return UsageQuery(store: store, pricing: pricing).range(family: family, from: from, to: to, granularity: granularity)
    }

    // Billing queries for the panel's bill page (on demand only).
    func billing(family: ProviderFamily, month: String) -> (MonthBilling, [MonthSummary])? {
        guard let store else { return nil }
        let q = UsageQuery(store: store, pricing: pricing)
        return (q.billing(family: family, month: month), q.monthSummaries(family: family))
    }
}

/// Main-actor façade observed by SwiftUI. Holds only the latest snapshot; replaced only when
/// the content actually changes, so idle redraws do not happen.
@MainActor
@Observable
public final class MonitorEngine {
    public private(set) var snapshot: MonitorSnapshot?
    public private(set) var isRefreshing = false
    public private(set) var lastRefreshAt: Date?
    public private(set) var lastError: String?
    public var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save(paths.settingsFile)
            let s = settings
            worker.queue.async { [worker] in worker.settings = s; worker.settingsChanged() }
        }
    }
    public var isOnline = true {
        didSet { let v = isOnline; worker.queue.async { [worker] in worker.online = v } }
    }

    @ObservationIgnored public let paths: TokPulsePaths
    @ObservationIgnored public let worker: EngineWorker
    /// Set by the app to post system notifications.
    @ObservationIgnored public var alertHandler: (([QuotaAlert]) -> Void)?

    public init(paths: TokPulsePaths = TokPulsePaths(), helperPath: String? = nil) {
        self.paths = paths
        paths.ensureDirectories()
        let w = EngineWorker(paths: paths, helperPath: helperPath)
        worker = w
        let s = AppSettings.load(paths.settingsFile)
        settings = s
        w.settings = s
        if let d = try? Data(contentsOf: paths.quotaCacheFile) {
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            snapshot = try? dec.decode(MonitorSnapshot.self, from: d)   // cached, shows its own timestamps
        }
        w.onSnapshot = { [weak self] snap in
            DispatchQueue.main.async {
                guard let self else { return }
                self.lastRefreshAt = snap.generatedAt
                if !Self.sameContent(self.snapshot, snap) { self.snapshot = snap }
            }
        }
        w.onError = { [weak self] e in DispatchQueue.main.async { self?.lastError = e } }
        w.onAlerts = { [weak self] alerts in DispatchQueue.main.async { self?.alertHandler?(alerts) } }
    }

    public func start() { worker.start() }
    public func pause() { worker.pause() }
    public func resume() { worker.resume() }
    public func panelWillOpen() { worker.panelWillOpen() }
    public func panelDidClose() { worker.panelDidClose() }

    /// Manual refresh — throttled to once per 30 s (still honours back-off inside the worker).
    public func manualRefresh() {
        guard !isRefreshing else { return }
        if let last = lastManual, Date().timeIntervalSince(last) < 30 { worker.scheduleRecompute(); return }
        lastManual = Date()
        isRefreshing = true
        worker.manualRefresh { DispatchQueue.main.async { self.isRefreshing = false } }
    }
    @ObservationIgnored private var lastManual: Date?

    public func billing(family: ProviderFamily, month: String, completion: @escaping @MainActor ((MonthBilling, [MonthSummary])?) -> Void) {
        worker.queue.async { [worker] in
            let r = worker.billing(family: family, month: month)
            DispatchQueue.main.async { completion(r) }
        }
    }

    public func range(family: ProviderFamily, from: Date, to: Date, granularity: UsageGranularity,
                      completion: @escaping @MainActor (RangeReport?) -> Void) {
        worker.queue.async { [worker] in
            let r = worker.range(family: family, from: from, to: to, granularity: granularity)
            DispatchQueue.main.async { completion(r) }
        }
    }

    public func configDirs(completion: @escaping @MainActor ([URL]) -> Void) {
        worker.queue.async { [worker] in let d = worker.configDirs; DispatchQueue.main.async { completion(d) } }
    }

    public func statusLineState(configDir: URL) -> StatusLineInstaller.InstallState {
        guard let h = worker.helperPath else { return .notInstalled }
        return StatusLineInstaller(paths: paths, helperPath: h).state(configDir: configDir)
    }

    /// Settings switch. Turning it off restores the original status line and remembers the
    /// choice so the default-on policy does not reinstall it.
    public func setStatusLine(enabled: Bool, configDir: URL) throws {
        guard let h = worker.helperPath else { return }
        let inst = StatusLineInstaller(paths: paths, helperPath: h)
        var s = settings
        if enabled {
            try inst.install(configDir: configDir)
            s.statusLineOptOut.removeAll { $0 == configDir.path }
        } else {
            try inst.uninstall(configDir: configDir)
            if !s.statusLineOptOut.contains(configDir.path) { s.statusLineOptOut.append(configDir.path) }
        }
        settings = s
        worker.scheduleRecompute()
    }

    public func statusLineError(configDir: URL, completion: @escaping @MainActor (String?) -> Void) {
        worker.queue.async { [worker] in
            let e = worker.statusLineErrors[configDir.path]
            DispatchQueue.main.async { completion(e) }
        }
    }

    nonisolated static func sameContent(_ a: MonitorSnapshot?, _ b: MonitorSnapshot) -> Bool {
        guard var a else { return false }
        a.generatedAt = b.generatedAt
        return a == b
    }
}
