import XCTest
@testable import TokPulseCore

final class PricingTests: XCTestCase {
    let p = PricingTable.bundled

    func testNormalization() {
        XCTAssertEqual(PricingTable.normalize("claude-sonnet-4-5-20250929"), "claude-sonnet-4-5")
        XCTAssertEqual(PricingTable.normalize("us.anthropic.claude-opus-4-1-20250805-v1:0"), "claude-opus-4-1")
        XCTAssertEqual(PricingTable.normalize("claude-opus-5-5[1m]"), "claude-opus-5-5")
        XCTAssertEqual(PricingTable.normalize("gpt-5.5"), "gpt-5-5")
        XCTAssertEqual(PricingTable.normalize("claude-3-5-sonnet@20241022"), "claude-3-5-sonnet")
    }

    func testLookupNeverFallsBackToOtherVersion() {
        XCTAssertEqual(p.price(for: "claude-opus-5-5")?.input, 4)
        XCTAssertEqual(p.price(for: "gpt-5-codex")?.key, "gpt-5")           // variant suffix inherits
        XCTAssertEqual(p.price(for: "gpt-5.1-codex-mini")?.key, "gpt-5-1-codex-mini")
        XCTAssertNil(p.price(for: "gpt-5.9"))                                // unknown version: no price
        XCTAssertNil(p.price(for: "claude-opus-9"))
    }

    func testCostFormulaAndLongContextTier() {
        var t = TokenCounts(); t.input = 1_000_000; t.output = 1_000_000; t.cacheWrite5m = 1_000_000; t.cacheWrite1h = 1_000_000; t.cacheRead = 1_000_000
        XCTAssertEqual(p.cost(model: "claude-opus-5-5", tokens: t)!, 4 + 20 + 5 + 8 + 0.2, accuracy: 1e-9)
        XCTAssertTrue(p.isLongContext(model: "claude-sonnet-4-5", promptTokens: 200_001))
        XCTAssertFalse(p.isLongContext(model: "claude-sonnet-4-5", promptTokens: 200_000))
        XCTAssertFalse(p.isLongContext(model: "claude-opus-5-5", promptTokens: 900_000))
        XCTAssertEqual(p.cost(model: "claude-sonnet-4-5", tokens: t, longContext: true)!, 6 + 22.5 + 7.5 + 12 + 0.6, accuracy: 1e-9)
    }

    func testBundledPricingMatchesProtocolCopy() throws {
        let here = URL(fileURLWithPath: #filePath)
        let proto = here.deletingLastPathComponent().appendingPathComponent("../../../protocol/pricing.json").standardized
        let bundled = Bundle.module.url(forResource: "pricing", withExtension: "json", subdirectory: nil)
            ?? Bundle(for: PricingTests.self).url(forResource: "pricing", withExtension: "json")
        let res = try XCTUnwrap(Bundle.allBundles.compactMap { $0.url(forResource: "pricing", withExtension: "json") }.first ?? bundled)
        XCTAssertEqual(try Data(contentsOf: proto), try Data(contentsOf: res), "macos resource copy of pricing.json is out of date")
    }
}

final class ParserTests: XCTestCase {
    func fixture(_ name: String) -> URL { Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures")! }

    func testClaudeDedupStreamingSidechainAndErrors() throws {
        let store = try UsageStore(inMemory: ())
        let ing = UsageIngestor(store: store, pricing: .bundled)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        try FileManager.default.copyItem(at: fixture("claude-transcript"), to: tmp)
        _ = ing.ingest(file: tmp, family: .claude)
        let rows = store.rows(family: .claude, from: .distantPast, to: .distantFuture)
        let total = rows.reduce(TokenCounts()) { $0 + $1.tokens }
        XCTAssertEqual(total.input, 16)
        XCTAssertEqual(total.output, 210)       // 150 (largest duplicate kept) + 50 + 10
        XCTAssertEqual(total.cacheWrite5m, 1000)
        XCTAssertEqual(total.cacheRead, 21000)  // sidechain replay of msg_2 not counted
        XCTAssertEqual(total.requests, 3)
        XCTAssertTrue(rows.contains { $0.model == "claude-opus-4-6-fast" })

        // Re-ingesting the same unchanged file is a no-op.
        XCTAssertEqual(ing.ingest(file: tmp, family: .claude).filesRead, 0)
        // A replaced file with the same lines (new inode) does not double count.
        let copy = tmp.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".jsonl")
        try FileManager.default.copyItem(at: tmp, to: copy)
        _ = ing.ingest(file: copy, family: .claude)
        let again = store.rows(family: .claude, from: .distantPast, to: .distantFuture).reduce(TokenCounts()) { $0 + $1.tokens }
        XCTAssertEqual(again, total)

        let q = UsageQuery(store: store, pricing: .bundled, calendar: Calendar(identifier: .gregorian))
        let cost = rows.compactMap { q.cost($0) }.reduce(0, +)
        XCTAssertEqual(cost, 0.01204 + 0.00061 + 0.00153, accuracy: 1e-9)
    }

    func testIncrementalAppendKeepsPartialLine() throws {
        let store = try UsageStore(inMemory: ())
        let ing = UsageIngestor(store: store, pricing: .bundled)
        let lines = try String(contentsOf: fixture("claude-transcript"), encoding: .utf8).split(separator: "\n")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        // First write: two complete lines + half of the third.
        let firstPart = lines[0] + "\n" + lines[1] + "\n" + lines[4].prefix(40)
        try firstPart.write(to: tmp, atomically: false, encoding: .utf8)
        _ = ing.ingest(file: tmp, family: .claude)
        var t = store.rows(family: .claude, from: .distantPast, to: .distantFuture).reduce(TokenCounts()) { $0 + $1.tokens }
        XCTAssertEqual(t.requests, 1)
        // Append the rest of line 5 (msg_2).
        let h = try FileHandle(forWritingTo: tmp); h.seekToEndOfFile()
        h.write(String(lines[4].dropFirst(40) + "\n").data(using: .utf8)!); try h.close()
        _ = ing.ingest(file: tmp, family: .claude)
        t = store.rows(family: .claude, from: .distantPast, to: .distantFuture).reduce(TokenCounts()) { $0 + $1.tokens }
        XCTAssertEqual(t.requests, 2)
        XCTAssertEqual(t.output, 150)
    }

    func testCodexDeltasCachedSplitAndRateLimits() throws {
        let store = try UsageStore(inMemory: ())
        let ing = UsageIngestor(store: store, pricing: .bundled)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
        try FileManager.default.copyItem(at: fixture("codex-rollout"), to: tmp)
        _ = ing.ingest(file: tmp, family: .codex)
        let rows = store.rows(family: .codex, from: .distantPast, to: .distantFuture)
        let t = rows.reduce(TokenCounts()) { $0 + $1.tokens }
        XCTAssertEqual(t.input, 500)
        XCTAssertEqual(t.cacheRead, 2500)
        XCTAssertEqual(t.output, 300)
        XCTAssertEqual(t.reasoning, 40)
        XCTAssertEqual(t.requests, 2)       // duplicate cumulative event skipped
        XCTAssertEqual(rows.first?.model, "gpt-5.5")
        let q = UsageQuery(store: store, pricing: .bundled)
        XCTAssertEqual(rows.compactMap { q.cost($0) }.reduce(0, +), 0.01275, accuracy: 1e-9)

        let rl = try XCTUnwrap(ing.latestCodexRateLimits)
        XCTAssertEqual(rl.planType, "plus")
        XCTAssertEqual(rl.windows.count, 2)
        XCTAssertEqual(rl.windows[0].usedPercent, 12.5)
        XCTAssertEqual(rl.windows[0].label, "5 小时额度")
        XCTAssertEqual(rl.windows[0].resetsAt, Date(timeIntervalSince1970: 1796600000))
        XCTAssertEqual(rl.windows[1].label, "每周额度")
        XCTAssertEqual(rl.windows[1].resetsAt, DateParse.iso8601("2026-12-01T10:00:10.000Z"))
    }
}

final class AuthResolverTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_796_500_000)
    let dir = "/Users/u/.claude"
    let account = ClaudeOAuthAccount(accountUuid: "A-1", organizationUuid: "O-1", maskedEmail: "u***r@x.com", organizationType: "claude_max", billingType: nil)

    func cli(_ method: String, loggedIn: Bool = true, provider: String = "firstParty") -> ClaudeCLIStatus {
        ClaudeCLIStatus(loggedIn: loggedIn, authMethod: method, apiProvider: provider, configDirectory: dir)
    }

    func session(windows: Bool, baseHost: String? = nil, authToken: Bool = false, at: Date? = nil) -> StatusLineRecord {
        var env = StatusLineRecord.Env(); env.baseUrlHost = baseHost; env.authToken = authToken
        let w = windows ? [QuotaWindow(id: "five_hour", label: "5h", usedPercent: 20, resetsAt: now + 3600, observedAt: now, source: .claudeStatusLine)] : []
        return StatusLineRecord(session: UUID().uuidString, capturedAt: at ?? now, configDir: dir, version: "2", env: env, windows: w, gatewaySpendLimit: false)
    }

    func resolve(cli: ClaudeCLIStatus?, settings: ClaudeSettingsEvidence = .init(), sessions: [StatusLineRecord] = [],
                 projects: [String] = [], shell: [String] = []) -> ClaudeAuthResult {
        ClaudeAuthResolver.resolve(ClaudeAuthInputs(configDir: dir, cli: cli, cliAvailable: cli != nil, settings: settings, account: account,
                                                    projectOverrides: projects, shellOverrides: shell, sessions: sessions, now: now))
    }

    func testOfficialSubscription() {
        var status = cli("claude.ai")
        status.maskedEmail = "c***e@code.example"
        status.subscriptionType = "team"
        status.organizationUuid = "code-org"
        let r = resolve(cli: status)
        XCTAssertEqual(r.state.mode, .officialSubscription)
        XCTAssertEqual(r.identity?.maskedEmail, "c***e@code.example")
        XCTAssertEqual(r.identity?.planLabel, "Team")
        XCTAssertEqual(r.identity?.organizationUuid, "code-org")
        XCTAssertNil(r.identity?.accountUuid, "Do not copy the historical login's UUID onto a CLI identity")
        XCTAssertEqual(r.recordIdentity?.planLabel, "Max")
    }

    func testTeamSubscriptionWithStaleProfileHidesOldEmail() {
        var status = cli("claude.ai")
        status.subscriptionType = "team"
        status.maskedEmail = account.maskedEmail
        status.organizationUuid = account.organizationUuid
        let r = resolve(cli: status)
        XCTAssertEqual(r.identity?.planLabel, "Team")
        XCTAssertNil(r.identity?.maskedEmail)
        XCTAssertNil(r.identity?.accountUuid)
        XCTAssertNil(r.identity?.organizationUuid)
        XCTAssertNotNil(r.identityWarning)
        XCTAssertEqual(r.recordIdentity?.maskedEmail, account.maskedEmail, "Desktop can still label its matching historical account")
    }

    func testTokenLoginDoesNotBorrowHistoricalIdentity() {
        let r = resolve(cli: cli("oauth_token"), sessions: [session(windows: true)])
        XCTAssertNotNil(r.identity)
        XCTAssertNil(r.identity?.maskedEmail)
        XCTAssertNil(r.identity?.planLabel)
        XCTAssertNil(r.identity?.accountUuid)
    }

    func testOfficialLoginWithoutLocalProfileStillProducesCard() {
        let r = ClaudeAuthResolver.resolve(ClaudeAuthInputs(configDir: dir, cli: cli("claude.ai"),
            cliAvailable: true, settings: .init(), account: nil, now: now))
        XCTAssertNotNil(r.identity)
        XCTAssertNil(r.identity?.maskedEmail)
    }

    func testCLIParsingAndInspectionEnvironment() throws {
        let status = try XCTUnwrap(ClaudeCLIStatus.parse(Data(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","email":"code@example.com","orgId":"code-org","subscriptionType":"team"}"#.utf8)))
        XCTAssertEqual(status.organizationUuid, "code-org")
        XCTAssertEqual(status.maskedEmail, "c***e@example.com")
        let paths = TokPulsePaths(home: URL(fileURLWithPath: "/test-home"))
        let collector = ClaudeAuthCollector(paths: paths, claudeExecutable: nil)
        let inherited = ["ANTHROPIC_AUTH_TOKEN": "example-secret", "ANTHROPIC_BASE_URL": "https://proxy.example",
                         "CLAUDE_CONFIG_DIR": "/other", "CLAUDE_CODE_ACCOUNT_UUID": "old-account",
                         "PATH": "/bin", "HTTPS_PROXY": "http://localhost:7890"]
        let env = collector.inspectionEnvironment(inherited, configDir: paths.defaultClaudeConfigDir)
        XCTAssertNil(env["ANTHROPIC_AUTH_TOKEN"])
        XCTAssertNil(env["ANTHROPIC_BASE_URL"])
        XCTAssertNil(env["CLAUDE_CODE_ACCOUNT_UUID"])
        XCTAssertNil(env["CLAUDE_CONFIG_DIR"])
        XCTAssertEqual(env["PATH"], "/bin")
        XCTAssertEqual(env["HTTPS_PROXY"], "http://localhost:7890")
        XCTAssertEqual(collector.inspectionEnvironment(inherited, configDir: URL(fileURLWithPath: "/team"))["CLAUDE_CONFIG_DIR"], "/team")
    }

    func testThirdPartyOverridesExistingOfficialLogin() {
        var s = ClaudeSettingsEvidence(); s.authToken = true; s.baseUrlHost = "proxy.example.com"; s.sources = ["用户配置"]
        let r = resolve(cli: cli("oauth_token"), settings: s)
        XCTAssertEqual(r.state.mode, .thirdPartyApi)
        XCTAssertEqual(r.state.endpointHost, "proxy.example.com")
        XCTAssertNil(r.identity, "API mode must never expose the historical official account")
        XCTAssertNotNil(r.recordIdentity)
    }

    func testOfficialApiKey() {
        var s = ClaudeSettingsEvidence(); s.apiKey = true
        XCTAssertEqual(resolve(cli: cli("api_key"), settings: s).state.mode, .officialApiKey)
        var h = ClaudeSettingsEvidence(); h.apiKeyHelper = true
        XCTAssertEqual(resolve(cli: cli("api_key_helper"), settings: h).state.mode, .officialApiKey)
    }

    func testCloudProvider() {
        var s = ClaudeSettingsEvidence(); s.useBedrock = true
        let r = resolve(cli: cli("third_party", provider: "bedrock"), settings: s)
        XCTAssertEqual(r.state.mode, .cloudProvider)
        XCTAssertEqual(r.state.cloudProvider, "Amazon Bedrock")
    }

    func testLoggedOutAndExpired() {
        XCTAssertEqual(resolve(cli: cli("none", loggedIn: false)).state.mode, .loggedOut)
        var c = cli("claude.ai"); c.loginExpiresAt = now - 60
        XCTAssertEqual(resolve(cli: c).state.mode, .expired)
    }

    func testLoginRecordAloneIsNotEnough() {
        let r = resolve(cli: nil)
        XCTAssertEqual(r.state.mode, .unknown)
        XCTAssertNil(r.identity)
    }

    func testLiveSessionsDisagreeMeansMixed() {
        let r = resolve(cli: cli("claude.ai"), sessions: [session(windows: true), session(windows: false, baseHost: "proxy.example.com", authToken: true)])
        XCTAssertEqual(r.state.mode, .mixedMode)
        XCTAssertEqual(r.state.confidence, .observed)
        XCTAssertNotNil(r.identity, "official part of a mixed setup still shows its account")
    }

    func testTerminalSessionContradictsConfig() {
        let r = resolve(cli: cli("claude.ai"), sessions: [session(windows: false, baseHost: "proxy.example.com", authToken: true)])
        XCTAssertEqual(r.state.mode, .mixedMode)
        XCTAssertTrue(r.state.notes.contains { $0.contains("配置文件显示为「官方订阅」") })
    }

    func testStaleSessionsIgnored() {
        let old = session(windows: false, baseHost: "proxy.example.com", authToken: true, at: now - 7 * 3600)
        XCTAssertEqual(resolve(cli: cli("claude.ai"), sessions: [old]).state.mode, .officialSubscription)
    }

    func testProjectAndShellOverridesMakeOfficialMixed() {
        XCTAssertEqual(resolve(cli: cli("claude.ai"), projects: ["abc"]).state.mode, .mixedMode)
        XCTAssertEqual(resolve(cli: cli("claude.ai"), shell: ["ANTHROPIC_BASE_URL"]).state.mode, .mixedMode)
        XCTAssertEqual(resolve(cli: cli("claude.ai"), shell: ["CLAUDE_CONFIG_DIR"]).state.mode, .officialSubscription)
    }

    func testCodexModes() {
        var cfg = CodexConfig(); cfg.modelProvider = "custom"; cfg.providerBaseUrlHost = "api.example.cn"
        let third = CodexAuthResolver.resolve(CodexAuthInputs(codexHome: "/h", authFileExists: true, authMode: nil, hasStoredApiKey: true, hasChatGPTTokens: false, config: cfg))
        XCTAssertEqual(third.0.mode, .thirdPartyApi)
        XCTAssertEqual(third.0.endpointHost, "api.example.cn")
        let chat = CodexAuthResolver.resolve(CodexAuthInputs(codexHome: "/h", authFileExists: true, authMode: "chatgpt", hasStoredApiKey: false, hasChatGPTTokens: true, config: CodexConfig(),
                                                             appServer: .init(type: "chatgpt", maskedEmail: "a***b@c.com", planType: "pro")))
        XCTAssertEqual(chat.0.mode, .officialSubscription)
        XCTAssertEqual(chat.1?.planLabel, "Pro")
        let key = CodexAuthResolver.resolve(CodexAuthInputs(codexHome: "/h", authFileExists: true, authMode: "apikey", hasStoredApiKey: true, hasChatGPTTokens: false, config: CodexConfig()))
        XCTAssertEqual(key.0.mode, .officialApiKey)
        let none = CodexAuthResolver.resolve(CodexAuthInputs(codexHome: "/h", authFileExists: false, authMode: nil, hasStoredApiKey: false, hasChatGPTTokens: false, config: CodexConfig()))
        XCTAssertEqual(none.0.mode, .loggedOut)
    }

    func testCodexTomlParsing() {
        let c = CodexConfig.parse("""
        model = "gpt-5.5"
        model_provider = "custom"  # comment
        [model_providers.custom]
        name = "x"
        base_url = "https://api.example.cn/v1"
        [profiles.work]
        model_provider = "openai"
        """)
        XCTAssertEqual(c.modelProvider, "custom")
        XCTAssertEqual(c.providerBaseUrlHost, "api.example.cn")
    }
}

final class QuotaTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_796_500_000)

    func codeResult(_ uuid: String?, mode: AuthMode = .officialSubscription, dir: String = "/c") -> ClaudeAuthResult {
        let id = AccountIdentity(accountUuid: uuid, organizationUuid: "org", maskedEmail: "m***@x.com", planLabel: "Pro")
        return ClaudeAuthResult(state: AuthState(client: .claudeCode, mode: mode, confidence: .configured, configDirectory: dir),
                                identity: mode == .officialSubscription ? id : nil, recordIdentity: id)
    }

    func capture(dir: String = "/c", used: Double, at: Date, reset: Date?) -> StatusLineRecord {
        StatusLineRecord(session: "s", capturedAt: at, configDir: dir, version: nil, env: .init(),
                         windows: [QuotaWindow(id: "five_hour", label: "5h", usedPercent: used, resetsAt: reset, observedAt: at, source: .claudeStatusLine)],
                         gatewaySpendLimit: false)
    }

    func desktop(_ uuid: String, used: Double, at: Date) -> ClaudeDesktopSnapshot {
        ClaudeDesktopSnapshot(installed: true, accountUuid: uuid, latestSample: .init(at: at, organizationUuid: "org", fiveHourUsed: used, sevenDayUsed: 10), historyFileFound: true)
    }

    func testScenarioA_sameAccountStillSeparateCards() {
        let accts = QuotaAggregator.claudeAccounts(code: [(codeResult("u1"), [capture(used: 30, at: now - 600, reset: now + 3600)])],
                                                   desktop: desktop("u1", used: 35, at: now - 60), now: now)
        XCTAssertEqual(accts.count, 2, "Code and Desktop are checked and shown separately, even on the same account")
        XCTAssertEqual(accts[0].clients, [.claudeCode])
        XCTAssertEqual(accts[1].clients, [.claudeDesktop])
        XCTAssertNotEqual(accts[0].id, accts[1].id)
        let code = accts[0].windows.first { $0.id == "five_hour" }!
        XCTAssertEqual(code.usedPercent, 30)                     // Code's own reading, not Desktop's newer one
        XCTAssertEqual(code.resetsAt, now + 3600)
        let desk = accts[1].windows.first { $0.id == "five_hour" }!
        XCTAssertEqual(desk.usedPercent, 35)
        XCTAssertNil(desk.resetsAt, "Desktop's local record has no reset time; never borrowed from Code")
        XCTAssertEqual(accts[1].identity.maskedEmail, "m***@x.com")  // label only, via reliable UUID match
    }

    func testDesktopFreshnessHint() {
        var d = desktop("u1", used: 5, at: now - 60)
        XCTAssertNil(d.freshnessHint(now: now))
        d = desktop("u1", used: 5, at: now - 3600)
        XCTAssertTrue(d.freshnessHint(now: now)!.contains("刷新"))       // tray never used → polling paused
        d.lastTrayOpenAt = now - 2 * 3600
        XCTAssertTrue(d.freshnessHint(now: now)!.contains("15 分钟"))    // polling active, Desktop just not running
        d.lastTrayOpenAt = now - 25 * 3600
        XCTAssertTrue(d.freshnessHint(now: now)!.contains("刷新"))
        XCTAssertEqual(d.accountId, "claude-desktop:u1")
    }

    func testStaleness() {
        let fh = QuotaWindow(id: "five_hour", label: "5h", usedPercent: 10, resetsAt: nil, windowMinutes: 300, observedAt: now - 45 * 60, source: .claudeDesktopLocalHistory)
        XCTAssertTrue(fh.isStale(now: now))
        XCTAssertTrue(fh.isReliable(now: now))
        XCTAssertFalse(fh.isReliable(now: now + 60 * 60))
        let wk = QuotaWindow(id: "seven_day", label: "7d", usedPercent: 10, resetsAt: nil, windowMinutes: 10080, observedAt: now - 45 * 60, source: .claudeDesktopLocalHistory)
        XCTAssertFalse(wk.isStale(now: now))
    }

    func testScenarioB_apiCodeOfficialDesktop() {
        let accts = QuotaAggregator.claudeAccounts(code: [(codeResult("u1", mode: .thirdPartyApi), [])],
                                                   desktop: desktop("u1", used: 5, at: now), now: now)
        XCTAssertEqual(accts.count, 1)
        XCTAssertEqual(accts[0].clients, [.claudeDesktop])
        XCTAssertEqual(accts[0].identity.maskedEmail, "m***@x.com")  // label borrowed via reliable UUID match
    }

    func testScenarioC_differentAccountsStaySeparate() {
        let accts = QuotaAggregator.claudeAccounts(code: [(codeResult("u1"), [capture(used: 30, at: now, reset: nil)])],
                                                   desktop: desktop("u2", used: 5, at: now), now: now)
        XCTAssertEqual(accts.count, 2)
        XCTAssertNil(accts[1].identity.maskedEmail, "unmatched Desktop account must not borrow another identity")
    }

    func testScenarioD_desktopOnly() {
        let accts = QuotaAggregator.claudeAccounts(code: [], desktop: desktop("u2", used: 5, at: now), now: now)
        XCTAssertEqual(accts.count, 1)
        XCTAssertEqual(accts[0].clients, [.claudeDesktop])
    }

    func testFreshnessFollowsVisibleAccount() {
        let accounts = QuotaAggregator.claudeAccounts(code: [(codeResult("u1"), [capture(used: 30, at: now - 60, reset: now + 3600)])],
            desktop: desktop("u2", used: 5, at: now - 17 * 3600), now: now)
        let family = FamilySnapshot(family: .claude, auth: [], accounts: accounts, usage: UsageSummary(family: .claude), dataNotes: [])
        XCTAssertEqual(family.quotaReadStatus(selectedID: accounts[0].id, now: now), .current(now - 60))
        XCTAssertEqual(family.quotaReadStatus(selectedID: accounts[1].id, now: now), .stale(now - 17 * 3600))
        XCTAssertEqual(family.quotaReadStatus(selectedID: "old-card-id", now: now), .current(now - 60))
        XCTAssertEqual(family.selectedAccount(id: "old-card-id")?.id, accounts[0].id)
        XCTAssertEqual(family.quotaReadStatus(selectedID: accounts[0].id, now: now + 3601), .waiting)
    }

    func testUnknownAccountsDoNotShareQuotaHistoryBetweenSessions() {
        let result = codeResult(nil)
        var first = capture(used: 10, at: now - 60, reset: now + 3600)
        first.session = "first-login"
        var second = capture(used: 90, at: now, reset: now + 3600)
        second.session = "second-login"
        let before = QuotaAggregator.claudeAccounts(code: [(result, [first])], desktop: nil, now: now)
        let after = QuotaAggregator.claudeAccounts(code: [(result, [first, second])], desktop: nil, now: now)
        XCTAssertNotEqual(before[0].id, after[0].id)
        XCTAssertEqual(after[0].windows[0].usedPercent, 90)
    }

    func testDesktopKeepsItsOwnProfileWhenCodeReportsAnotherPlan() {
        var result = codeResult("u1")
        result.identity?.planLabel = "Team"
        let accounts = QuotaAggregator.claudeAccounts(code: [(result, [])], desktop: desktop("u1", used: 20, at: now), now: now)
        XCTAssertEqual(accounts[0].identity.planLabel, "Team")
        XCTAssertEqual(accounts[1].identity.planLabel, "Pro")
    }

    func testHealthUsesTightestAndIgnoresStaleOrReset() {
        let a = AccountQuota(id: "a", family: .claude, identity: .init(), clients: [.claudeCode], windows: [
            QuotaWindow(id: "five_hour", label: "5h", usedPercent: 75, resetsAt: now + 100, observedAt: now - 60, source: .claudeStatusLine),
            QuotaWindow(id: "seven_day", label: "7d", usedPercent: 95, resetsAt: now - 10, observedAt: now - 600, source: .claudeStatusLine),
        ], updatedAt: now)
        let (level, _) = QuotaAggregator.health(accounts: [a], now: now)
        XCTAssertEqual(level, .warning)      // 25% left on 5h; 7d window already reset → awaiting update, ignored
        XCTAssertEqual(QuotaAggregator.health(accounts: [], now: now).0, .unknown)
    }

    func testThresholds() {
        XCTAssertEqual(HealthLevel.forRemaining(31), .ok)
        XCTAssertEqual(HealthLevel.forRemaining(30), .warning)
        XCTAssertEqual(HealthLevel.forRemaining(10), .warning)
        XCTAssertEqual(HealthLevel.forRemaining(9.9), .critical)
    }

    func testAwaitingUpdateNeverAssumesFull() {
        let w = QuotaWindow(id: "five_hour", label: "5h", usedPercent: 90, resetsAt: now - 1, observedAt: now - 100, source: .claudeStatusLine)
        XCTAssertTrue(w.isAwaitingUpdate(now: now))
        XCTAssertEqual(w.usedPercent, 90)
    }
}

final class StatusLineTests: XCTestCase {
    var root: URL!
    override func setUp() { root = FileManager.default.temporaryDirectory.appendingPathComponent("tp-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func testInstallChainsAndUninstallRestores() throws {
        let cfg = root.appendingPathComponent("claude"); try FileManager.default.createDirectory(at: cfg, withIntermediateDirectories: true)
        let original: [String: Any] = ["type": "command", "command": "~/.claude/statusline.sh", "padding": 2]
        try JSON.writeAtomically(["model": "opus", "statusLine": original, "env": ["X": "1"]], to: cfg.appendingPathComponent("settings.json"))
        let paths = TokPulsePaths(home: root, appSupport: root.appendingPathComponent("app"))
        let inst = StatusLineInstaller(paths: paths, helperPath: "/Apps/TokPulse.app/Contents/MacOS/tokpulse-statusline")
        XCTAssertEqual(inst.state(configDir: cfg), .notInstalled)
        try inst.install(configDir: cfg)
        let s = JSON.object(at: cfg.appendingPathComponent("settings.json"))!
        let line = s["statusLine"] as! [String: Any]
        XCTAssertTrue((line["command"] as! String).contains("tokpulse-statusline"))
        XCTAssertEqual(line["padding"] as? Int, 2)                 // user's extra fields kept
        XCTAssertEqual(s["model"] as? String, "opus")              // unrelated settings untouched
        XCTAssertEqual(inst.state(configDir: cfg), .installed(chained: true))
        try inst.install(configDir: cfg)                           // idempotent: does not chain to itself
        let chain = JSON.object(at: paths.statusLineChainFile)!["chains"] as! [String: Any]
        let entry = chain[cfg.path] as! [String: Any]
        XCTAssertEqual((entry["original"] as! [String: Any])["command"] as? String, "~/.claude/statusline.sh")
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: paths.backupsDir.path).isEmpty)

        try inst.uninstall(configDir: cfg)
        let restored = JSON.object(at: cfg.appendingPathComponent("settings.json"))!["statusLine"] as! [String: Any]
        XCTAssertEqual(restored["command"] as? String, "~/.claude/statusline.sh")
        XCTAssertEqual(restored["padding"] as? Int, 2)
        XCTAssertEqual(inst.state(configDir: cfg), .notInstalled)
    }

    func testUninstallWithoutOriginalRemovesKeyAndRespectsUserChanges() throws {
        let cfg = root.appendingPathComponent("c2"); try FileManager.default.createDirectory(at: cfg, withIntermediateDirectories: true)
        let paths = TokPulsePaths(home: root, appSupport: root.appendingPathComponent("app"))
        let inst = StatusLineInstaller(paths: paths, helperPath: "/x/tokpulse-statusline")
        try inst.install(configDir: cfg)   // no settings.json at all before
        try inst.uninstall(configDir: cfg)
        XCTAssertNil(JSON.object(at: cfg.appendingPathComponent("settings.json"))!["statusLine"])
        // User replaced our command after install → uninstall must not touch their settings.
        try inst.install(configDir: cfg)
        var s = JSON.object(at: cfg.appendingPathComponent("settings.json"))!
        s["statusLine"] = ["type": "command", "command": "mine.sh"]
        try JSON.writeAtomically(s, to: cfg.appendingPathComponent("settings.json"))
        try inst.uninstall(configDir: cfg)
        XCTAssertEqual((JSON.object(at: cfg.appendingPathComponent("settings.json"))!["statusLine"] as! [String: Any])["command"] as? String, "mine.sh")
    }

    func testDefaultOnPolicy() throws {
        let fm = FileManager.default
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b"), c = root.appendingPathComponent("c")
        for d in [a, b, c] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        let orig: [String: Any] = ["type": "command", "command": "orca-statusline.sh"]
        try JSON.writeAtomically(["statusLine": orig], to: a.appendingPathComponent("settings.json"))
        let paths = TokPulsePaths(home: root, appSupport: root.appendingPathComponent("app"))
        let inst = StatusLineInstaller(paths: paths, helperPath: "/Applications/TokPulse.app/Contents/MacOS/tokpulse-statusline")
        let missing = root.appendingPathComponent("missing")
        XCTAssertTrue(inst.ensureDefault(configDirs: [a, b, c, missing], optedOut: [c.path]).isEmpty)
        XCTAssertEqual(inst.state(configDir: a), .installed(chained: true))   // Orca's command chained
        XCTAssertEqual(inst.state(configDir: b), .installed(chained: false))
        XCTAssertEqual(inst.state(configDir: c), .notInstalled)               // user switched it off
        XCTAssertFalse(fm.fileExists(atPath: missing.path))

        // Idempotent: a second pass writes nothing.
        let m1 = try fm.attributesOfItem(atPath: a.appendingPathComponent("settings.json").path)[.modificationDate] as! Date
        inst.ensureDefault(configDirs: [a, b], optedOut: [])
        let m2 = try fm.attributesOfItem(atPath: a.appendingPathComponent("settings.json").path)[.modificationDate] as! Date
        XCTAssertEqual(m1, m2)

        // Another tool takes the status line back → leave it alone (no tug-of-war).
        try JSON.writeAtomically(["statusLine": orig], to: a.appendingPathComponent("settings.json"))
        XCTAssertEqual(inst.state(configDir: a), .replaced)
        inst.ensureDefault(configDirs: [a], optedOut: [])
        XCTAssertEqual((JSON.object(at: a.appendingPathComponent("settings.json"))!["statusLine"] as! [String: Any])["command"] as? String, "orca-statusline.sh")

        // App moved → helper path refreshed, original chain kept.
        let moved = StatusLineInstaller(paths: paths, helperPath: "/Users/x/Applications/TokPulse.app/Contents/MacOS/tokpulse-statusline")
        XCTAssertTrue(moved.needsPathUpdate(configDir: b))
        moved.ensureDefault(configDirs: [b], optedOut: [])
        XCTAssertFalse(moved.needsPathUpdate(configDir: b))

        // Our command without a chain record is repaired once, not rewritten forever.
        var chains = JSON.object(at: paths.statusLineChainFile)!["chains"] as! [String: Any]
        chains.removeValue(forKey: b.path)
        try JSON.writeAtomically(["schema": "tokpulse.statusline-chain/1", "chains": chains], to: paths.statusLineChainFile)
        XCTAssertEqual(moved.state(configDir: b), .inconsistent)
        moved.ensureDefault(configDirs: [b], optedOut: [])
        XCTAssertEqual(moved.state(configDir: b), .installed(chained: false))

        // Translocated copies never install.
        let trans = StatusLineInstaller(paths: paths, helperPath: "/private/var/folders/x/AppTranslocation/y/TokPulse.app/Contents/MacOS/tokpulse-statusline")
        trans.ensureDefault(configDirs: [c], optedOut: [])
        XCTAssertEqual(trans.state(configDir: c), .notInstalled)
    }

    func testRecordParsingWhitelistAndGateway() {
        let r = StatusLineRecord.parse(["schema": "tokpulse.statusline/1", "session": "abc", "capturedAt": 1796500000, "configDir": "/c",
                                        "env": ["authToken": false, "baseUrlHost": NSNull()],
                                        "rateLimits": ["five_hour": ["usedPercentage": 23.5, "resetsAt": 1796510000],
                                                       "seven_day": ["usedPercentage": 41.2, "resetsAt": 1796900000]],
                                        "gatewaySpendLimit": false])!
        XCTAssertEqual(r.windows.map(\.id), ["five_hour", "seven_day"])
        XCTAssertEqual(r.observedMode?.mode, .officialSubscription)
        let g = StatusLineRecord.parse(["schema": "tokpulse.statusline/1", "session": "g", "capturedAt": 1796500000, "configDir": "/c",
                                        "rateLimits": [:] as [String: Any], "gatewaySpendLimit": true])!
        XCTAssertTrue(g.windows.isEmpty, "spend_limit must never become subscription quota")
        XCTAssertEqual(g.observedMode?.mode, .cloudProvider)
    }

    func testRedaction() {
        XCTAssertEqual(Redact.email("alice.smith@gmail.com"), "a***h@gmail.com")
        XCTAssertEqual(Redact.host(fromURL: "http://user:pw@100.71.197.21:5002/v1?k=secret"), "100.71.*.*")
        XCTAssertEqual(Redact.host(fromURL: "https://api.example.com/v1"), "api.example.com")
        XCTAssertEqual(Redact.planLabel("claude_max_20x"), "Max 20x")
    }
}
