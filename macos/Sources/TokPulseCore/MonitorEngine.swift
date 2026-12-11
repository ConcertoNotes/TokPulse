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
    /// Background refresh for active quota queries and local file checks.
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
    private var online = true
    private var paused = false
    var initialScanDone = false
    var onSnapshot: ((MonitorSnapshot) -> Void)?
    var onClientQuotas: (([ProviderFamily: ClientQuotaReading], Set<ProviderFamily>) -> Void)?
    var onError: ((String) -> Void)?
    var onAlerts: (([QuotaAlert]) -> Void)?
    private var lastDesktopSeeded: Date?
    private var alertState: [String: String] = [:]
    private var timerMinutes = 0
    private(set) var claudeResults: [(ClaudeAuthResult, URL)] = []
    private var claudeInputs: [(ClaudeAuthInputs, URL)] = []
    private static let polledFamilies = ProviderFamily.quotaFamilies.filter { $0 != .claude }
    private var quotaPolls: [ProviderFamily: ClientQuotaPoll] = [:]
    private var quotaTimer: DispatchSourceTimer?
    private var quotaRecoveredAt: Date?
    private let quotaQueue = OperationQueue()
    private var codexAccount: CodexAppServer.Account?
    private var codexAuthStamp: Date?
    private var codexLogSince: Date?
    private var codexPollRestartNeeded = false
    private var lastAuthRunAt: Date?
    private var pendingChanged: Set<String> = []
    private var clientUsage: ClientUsageIngestor?
    private var lastClientScanAt: Date?
    private var clientHistoryChanged = false
    private let clientScanQueue = DispatchQueue(label: "tokpulse.client-usage", qos: .utility)
    private var clientScanRunning = false
    private var clientScanFinished = false
    private var clientScanPending = false
    private var clientScanCompletions: [() -> Void] = []
    private var ingestScheduled = false
    private var authScheduled = false
    private var recomputeScheduled = false
    private var fileStamps: [String: Date] = [:]
    private var claudeExe: String?
    /// Only the menu-bar app applies the default-on status line policy (not the CLI).
    private var autoInstallStatusLine = false
    private(set) var statusLineErrors: [String: String] = [:]

    public init(paths: TokPulsePaths, helperPath: String?) {
        self.paths = paths
        self.helperPath = helperPath
        quotaQueue.name = "tokpulse.quota"
        quotaQueue.qualityOfService = .utility
        quotaQueue.maxConcurrentOperationCount = 2
    }

    // MARK: lifecycle

    /// Synchronous setup + first snapshot (used by the CLI and by `start`).
    @discardableResult
    public func bootstrap(dbURL: URL? = nil) -> MonitorSnapshot {
        claudeExe = ProcessRunner.locate("claude", home: paths.home)
        do {
            let s = try UsageStore(url: dbURL ?? paths.databaseFile)
            store = s
            ingestor = UsageIngestor(store: s, pricing: pricing)
            clientUsage = ClientUsageIngestor(store: s, pricing: pricing, home: paths.home)
        } catch {
            onError?("无法打开本地统计数据库: \(error)")
        }
        detectAuth(force: true)
        recompute()                                  // auth + quota visible before the long first scan
        _ = ingestor?.scan(roots: currentRoots())    // incremental after the first run
        if autoInstallStatusLine { scanClientUsage() }
        else { clientUsage?.scan() }
        initialScanDone = true
        // The diagnostics CLI is synchronous. The resident app uses the background scheduler.
        if !autoInstallStatusLine, settings.codexLiveQuery, quotaInterval > 0 {
            let (reading, account) = Self.readCodexQuota(home: paths.home, codexHome: codexHome)
            quotaPolls[.codex, default: ClientQuotaPoll()].finish(reading)
            codexAccount = account
        }
        return recompute()
    }

    func start() {
        queue.async { [self] in
            autoInstallStatusLine = true
            bootstrap()
            startWatching()
            startTimer()
            pollQuotas()
        }
    }

    func pause() {
        queue.async { [self] in
            paused = true
            if let t = timer, !timerSuspended { t.suspend(); timerSuspended = true }
            armQuotaTimer()
        }
    }

    func resume() {
        queue.async { [self] in
            queue.asyncAfter(deadline: .now() + 3) { [self] in   // let network / disks settle after wake
                guard paused else { return }
                paused = false
                if let t = timer, timerSuspended { t.resume(); timerSuspended = false }
                detectAuth(force: true)
                _ = ingestor?.scan(roots: currentRoots())
                scanClientUsage()
                quotaRecoveredAt = .now
                pollQuotas()
                recompute()
            }
        }
    }

    func networkChanged(online: Bool) {
        queue.async { [self] in
            guard self.online != online else { return }
            self.online = online
            if online { quotaRecoveredAt = .now }
            pollQuotas()
        }
    }

    func panelWillOpen() {
        queue.async { [self] in
            checkPolledFiles()
            if lastClientScanAt.map({ Date().timeIntervalSince($0) >= 30 }) ?? true { scanClientUsage() }
            if lastAuthRunAt.map({ Date().timeIntervalSince($0) >= 60 }) ?? true { detectAuth(force: false) }
            pollQuotas()
            recompute()
        }
    }

    func panelDidClose() { queue.async { [self] in store?.shrinkMemory() } }

    func manualRefresh(completion: @escaping () -> Void) {
        queue.async { [self] in
            detectAuth(force: true)
            _ = ingestor?.scan(roots: currentRoots())
            pollQuotas(manual: true)
            recompute()
            scanClientUsage(completion: completion)
        }
    }

    func refreshQuota(_ family: ProviderFamily) {
        queue.async { [self] in pollQuotas(manual: true, family: family) }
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
        let w = watcher ?? FileWatcher { [weak self] changed in self?.handle(changed: changed) }
        var watchPaths = [paths.statusLineDir.path, codexHome.path]
        watchPaths += configDirs.map(\.path)
        watchPaths += clientUsage?.watchDirectories.map(\.path) ?? []
        w.start(paths: watchPaths)
        watcher = w
    }

    private func scanClientUsage(completion: (() -> Void)? = nil) {
        guard let clientUsage else { completion?(); return }
        if let completion { clientScanCompletions.append(completion) }
        if clientScanRunning {
            clientScanPending = true
            return
        }
        lastClientScanAt = .now
        clientScanRunning = true
        clientScanQueue.async { [self] in
            let accepted = clientUsage.scan()
            queue.async { [self] in
                clientScanRunning = false
                if watcher != nil { startWatching() }
                let first = !clientScanFinished
                clientScanFinished = true
                if accepted > 0 || first { recompute() }
                if clientScanPending {
                    clientScanPending = false
                    scanClientUsage()
                } else {
                    let done = clientScanCompletions
                    clientScanCompletions.removeAll()
                    for completion in done { completion() }
                }
            }
        }
    }

    func importCursor(_ url: URL) throws -> Int {
        guard let clientUsage else { throw CursorUsageImportError.unreadable }
        let added = try clientUsage.importCursor(url)
        if added > 0 { recompute() }
        return added
    }

    var configDirs: [URL] { claudeResults.isEmpty ? [paths.defaultClaudeConfigDir] : claudeResults.map(\.1) }

    /// Background heartbeat at the user's interval (manual → 15 min, local file checks only),
    /// with 20 % leeway so the OS can coalesce wake-ups.
    private func startTimer() {
        if timerSuspended { timer?.resume() }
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
            self.scanClientUsage()
            self.detectAuth(force: false)
            self.recompute()
        }
        t.resume()
        timer = t
        if paused { t.suspend(); timerSuspended = true }
    }

    /// Called on the queue after settings change.
    func settingsChanged() {
        if timer != nil && timerMinutes != settings.refreshIntervalMinutes { startTimer() }
        if !settings.codexLiveQuery {
            quotaPolls[.codex]?.clearReading()
            codexAccount = nil
            publishQuotas()
        }
        pollQuotas()
        scheduleRecompute()
    }

    private func handle(changed: [String]) {
        queue.async { [self] in
            var authRelevant = false, statusLine = false
            for p in changed {
                if clientUsage?.changedHistory(p) == true { clientHistoryChanged = true; continue }
                if p.hasSuffix(".jsonl") { pendingChanged.insert(p); continue }
                if p.hasPrefix(paths.statusLineDir.path) { statusLine = true; continue }
                let name = (p as NSString).lastPathComponent
                if ["settings.json", "settings.local.json", ".credentials.json", "auth.json", "config.toml", ".claude.json"].contains(name) {
                    authRelevant = true
                }
            }
            if (!pendingChanged.isEmpty || clientHistoryChanged) && !ingestScheduled {
                ingestScheduled = true
                queue.asyncAfter(deadline: .now() + 1.5) { [self] in
                    ingestScheduled = false
                    let changedNow = Array(pendingChanged); pendingChanged.removeAll()
                    _ = ingestor?.ingest(changed: changedNow, roots: currentRoots())
                    if clientHistoryChanged {
                        clientHistoryChanged = false
                        scanClientUsage()
                    }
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

    private var quotaInterval: TimeInterval { Double(settings.refreshIntervalMinutes) * 60 }

    private func pollQuotas(manual: Bool = false, family: ProviderFamily? = nil) {
        defer { armQuotaTimer() }
        guard !paused, online else { return }
        let now = Date()
        let families = family.map { [$0] } ?? Self.polledFamilies
        var changed = false
        for family in families where Self.polledFamilies.contains(family) && (family != .codex || settings.codexLiveQuery) {
            var poll = quotaPolls[family] ?? ClientQuotaPoll()
            guard poll.begin(now: now, manual: manual, interval: quotaInterval, recoveredAt: quotaRecoveredAt) else { continue }
            quotaPolls[family] = poll
            changed = true
            let home = paths.home
            let codexHome = self.codexHome
            let authStamp = codexAuthStamp
            quotaQueue.addOperation { [weak self] in
                let reading: ClientQuotaReading
                var account: CodexAppServer.Account?
                if family == .codex {
                    let result = Self.readCodexQuota(home: home, codexHome: codexHome)
                    reading = result.0
                    account = result.1
                } else {
                    reading = ClientQuotaQuery.read(family, home: home)
                }
                let detectedAccount = account
                self?.queue.async { [weak self] in
                    self?.finishQuota(family, reading: reading, codexAccount: detectedAccount, authStamp: authStamp)
                }
            }
        }
        if changed { publishQuotas() }
    }

    private func armQuotaTimer() {
        quotaTimer?.cancel()
        quotaTimer = nil
        guard !paused, online, quotaInterval > 0 else { return }
        let now = Date()
        let next = Self.polledFamilies
            .filter { $0 != .codex || settings.codexLiveQuery }
            .compactMap { (quotaPolls[$0] ?? ClientQuotaPoll()).dueAt(interval: quotaInterval, recoveredAt: quotaRecoveredAt, now: now) }
            .min()
        guard let next else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + max(0, next.timeIntervalSince(now)), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.pollQuotas() }
        timer.resume()
        quotaTimer = timer
    }

    private static func readCodexQuota(home: URL, codexHome: URL) -> (ClientQuotaReading, CodexAppServer.Account?) {
        guard let executable = ProcessRunner.locate("codex", home: home) else { return (.init(status: .clientMissing), nil) }
        let inputs = CodexAuthInputs.collect(codexHome: codexHome)
        if CodexAuthResolver.resolve(inputs).0.mode.isApiMode { return (.init(status: .apiMode), nil) }
        guard let result = CodexAppServer.query(executable: executable, codexHome: codexHome, includeRateLimits: true) else {
            return (.init(status: .unavailable), nil)
        }
        return (result.quotaReading, result.account)
    }

    private func finishQuota(_ family: ProviderFamily, reading: ClientQuotaReading, codexAccount account: CodexAppServer.Account?,
                             authStamp: Date?) {
        if family == .codex {
            observeCodexAuthFile()
            if !settings.codexLiveQuery || codexAuthStamp != authStamp || codexPollRestartNeeded {
                quotaPolls[.codex]?.finish(.init(status: .unavailable))
                quotaPolls[.codex]?.clearReading()
                codexPollRestartNeeded = false
                publishQuotas()
                pollQuotas()
                scheduleRecompute()
                return
            }
            if let account {
                if let previous = codexAccount, !previous.matches(account) {
                    quotaPolls[.codex]?.clearReading()
                    codexLogSince = .now
                }
                codexAccount = account
            } else if reading.status != .unavailable {
                codexAccount = nil
            }
        }
        quotaPolls[family]?.finish(reading)
        publishQuotas()
        armQuotaTimer()
        scheduleRecompute()
    }

    private func publishQuotas() {
        onClientQuotas?(quotaPolls.compactMapValues(\.reading),
                        Set(quotaPolls.filter { $0.value.isRunning }.keys))
    }

    /// A credential-file replacement can switch the active account before the next poll.
    private func observeCodexAuthFile() {
        let auth = codexHome.appendingPathComponent("auth.json")
        let stamp = (try? auth.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        guard let previous = codexAuthStamp else {
            codexAuthStamp = stamp
            if stamp != .distantPast { codexLogSince = stamp }
            return
        }
        guard previous != stamp else { return }
        codexAuthStamp = stamp
        codexAccount = nil
        if stamp != .distantPast { codexLogSince = stamp }
        else { codexLogSince = .now }
        codexPollRestartNeeded = quotaPolls[.codex]?.isRunning == true
        quotaPolls[.codex]?.clearReading()
        publishQuotas()
        pollQuotas()
    }

    // MARK: snapshot

    @discardableResult
    func recompute() -> MonitorSnapshot {
        observeCodexAuthFile()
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
        let codexQuota = quotaPolls[.codex]?.reading
        let currentCodexAccount = codexAccount ?? (codexQuota?.status == .signInRequired ? .init(type: "signedOut", maskedEmail: nil, planType: nil) : nil)
        let cInputs = CodexAuthInputs.collect(codexHome: codexHome, appServer: currentCodexAccount, recentSessionProviders: recent.providers)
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
            var windows = codexQuota?.windows ?? []
            if let logRL = ingestor?.latestCodexRateLimits,
               logRL.observedAt >= (codexLogSince ?? .distantPast) {
                if codexQuota?.status != .available {
                    windows = QuotaAggregator.mergeWindows(windows, logRL.windows)
                } else {
                    let matching = logRL.windows.filter { log in
                        windows.contains { $0.id == log.id && ($0.windowMinutes == nil || log.windowMinutes == nil || $0.windowMinutes == log.windowMinutes) }
                    }
                    windows = QuotaAggregator.mergeWindows(windows, matching)
                }
                if cIdentity?.planLabel == nil, let p = Redact.planLabel(codexQuota?.plan ?? logRL.planType) {
                    cIdentity = cIdentity ?? AccountIdentity(); cIdentity?.planLabel = p
                }
            }
            let clients: [ClientKind] = desktopPresent ? [.codexCLI, .codexDesktop] : [.codexCLI]
            var notes = windows.isEmpty ? ["暂未获取到 Codex 额度数据"] : []
            if codexQuota?.status == .available && codexQuota?.ordinaryUsageAllowed == false &&
                windows.contains(where: { !$0.isStale(now: now) && !$0.isAwaitingUpdate(now: now) }) {
                notes.append("Codex 当前通报套餐内请求暂不可用。")
            }
            codexAccounts = [AccountQuota(id: "codex:\(Redact.hash(codexHome.path))", family: .codex,
                                          identity: cIdentity ?? AccountIdentity(), clients: clients, windows: windows,
                                          updatedAt: windows.map(\.observedAt).max(),
                                          notes: notes)]
        } else if cState.mode.isApiMode {
            codexApi = ApiModeInfo(client: .codexCLI, mode: cState.mode, label: cState.mode.label, endpointHost: cState.endpointHost)
        }
        if codexQuota?.status == .clientMissing { codexNotes.append("未找到 codex 命令") }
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
        let reliableCodex = codexAccounts.map { account in
            var current = account
            if codexQuota?.status != .available { current.windows.removeAll { $0.source == .codexAppServer } }
            return current
        }
        let observedClients = Self.polledFamilies.compactMap { family in
            family == .codex ? nil : quotaPolls[family]?.reading?.healthAccount(family: family, now: now)
        }
        let monitoredAccounts = claudeAccounts + reliableCodex + observedClients
        if settings.lowQuotaNotifications {
            if alertState.isEmpty, let d = try? Data(contentsOf: paths.appSupport.appendingPathComponent("alert-state.json")),
               let st = try? JSONDecoder().decode([String: String].self, from: d) { alertState = st }
            let plan = QuotaAlertPlanner.plan(accounts: monitoredAccounts, previous: alertState, now: now,
                                              warningBelow: settings.warningBelowPercent, criticalBelow: settings.criticalBelowPercent)
            if plan.state != alertState {
                alertState = plan.state
                if let d = try? JSONEncoder().encode(alertState) { try? JSON.writeAtomically(d, to: paths.appSupport.appendingPathComponent("alert-state.json")) }
            }
            if !plan.alerts.isEmpty { onAlerts?(plan.alerts) }
        }

        let (level, reason) = QuotaAggregator.health(accounts: monitoredAccounts, tightest: settings.healthUsesTightestWindow,
                                                     now: now, warningBelow: settings.warningBelowPercent,
                                                     criticalBelow: settings.criticalBelowPercent)
        var installed: [String] = []
        if let helperPath {
            let inst = StatusLineInstaller(paths: paths, helperPath: helperPath)
            installed = configDirs.filter { if case .installed = inst.state(configDir: $0) { return true }; return false }.map(\.path)
        }
        let snap = MonitorSnapshot(generatedAt: now, claude: claude, codex: codex, health: level, healthReason: reason,
                                   statusLine: StatusLineSummary(installedConfigDirs: installed, lastCaptureAt: sessions.first?.capturedAt,
                                                                 helperAvailable: helperPath != nil),
                                   todayTokens: query?.todayTokens(now: now),
                                   indexingUsageSources: clientScanRunning && !clientScanFinished,
                                   codexQuotaStatus: settings.codexLiveQuery ? codexQuota?.status : .disabled)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(snap) { try? JSON.writeAtomically(d, to: paths.quotaCacheFile) }
        onSnapshot?(snap)
        return snap
    }

    func range(family: ProviderFamily?, from: Date, to: Date, granularity: UsageGranularity,
               includeMonthSummaries: Bool) -> RangeReport? {
        guard let store else { return nil }
        let query = UsageQuery(store: store, pricing: pricing)
        var report = query.range(family: family, from: from, to: to, granularity: granularity)
        if includeMonthSummaries { report.recentMonths = query.monthSummaries(family: family) }
        return report
    }

    func recentActivity(family: ProviderFamily?) -> [UsageBucket] {
        guard let store else { return [] }
        return UsageQuery(store: store, pricing: pricing).recentActivity(family: family)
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
    public private(set) var cursorImportMessage: String?
    public private(set) var clientQuotas: [ProviderFamily: ClientQuotaReading] = [:]
    public private(set) var checkingClientQuotas: Set<ProviderFamily> = []
    public var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save(paths.settingsFile)
            let s = settings
            worker.queue.async { [worker] in worker.settings = s; worker.settingsChanged() }
        }
    }
    public var isOnline = true {
        didSet { worker.networkChanged(online: isOnline) }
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
        w.onClientQuotas = { [weak self] readings, checking in
            DispatchQueue.main.async {
                if self?.clientQuotas != readings { self?.clientQuotas = readings }
                if self?.checkingClientQuotas != checking { self?.checkingClientQuotas = checking }
            }
        }
    }

    public func start() { worker.start() }
    public func pause() { worker.pause() }
    public func resume() { worker.resume() }
    public func panelWillOpen() { worker.panelWillOpen() }
    public func panelDidClose() { worker.panelDidClose() }

    public func refreshClientQuota(_ family: ProviderFamily) { worker.refreshQuota(family) }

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

    public func range(family: ProviderFamily?, from: Date, to: Date, granularity: UsageGranularity, includeMonthSummaries: Bool = false,
                      completion: @escaping @MainActor (RangeReport?) -> Void) {
        worker.queue.async { [worker] in
            let r = worker.range(family: family, from: from, to: to, granularity: granularity, includeMonthSummaries: includeMonthSummaries)
            DispatchQueue.main.async { completion(r) }
        }
    }

    public func recentActivity(family: ProviderFamily?, completion: @escaping @MainActor ([UsageBucket]) -> Void) {
        worker.queue.async { [worker] in
            let days = worker.recentActivity(family: family)
            DispatchQueue.main.async { completion(days) }
        }
    }

    public func importCursor(from url: URL) {
        cursorImportMessage = "正在导入…"
        worker.queue.async { [worker] in
            let message: String
            do {
                let added = try worker.importCursor(url)
                message = added > 0 ? "已导入 \(added) 条 Cursor 记录" : "这些记录已导入"
            } catch {
                message = error.localizedDescription
            }
            DispatchQueue.main.async { self.cursorImportMessage = message }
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
