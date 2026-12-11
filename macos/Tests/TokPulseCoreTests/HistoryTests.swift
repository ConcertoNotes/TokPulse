import XCTest
@testable import TokPulseCore

final class ForecastTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_796_500_000)

    func window(used: Double, observed: Date, reset: Date?, id: String = "five_hour", minutes: Int? = 300) -> QuotaWindow {
        QuotaWindow(id: id, label: "5h", usedPercent: used, resetsAt: reset, windowMinutes: minutes, observedAt: observed, source: .claudeStatusLine)
    }

    func testLinearBurnRunsOutBeforeReset() {
        // 20 % → 50 % over the last hour: 30 pts/h → 100 % in 1 h 40 min; reset is in 3 h.
        let hist = stride(from: 0, through: 60, by: 10).map { QuotaPoint(at: now.addingTimeInterval(Double($0 - 60) * 60), used: 20 + Double($0) * 0.5) }
        let f = QuotaForecaster.forecast(window: window(used: 50, observed: now, reset: now + 3 * 3600), history: hist, now: now)
        XCTAssertEqual(f.kind, .exhaustsBeforeReset)
        XCTAssertEqual(f.ratePerHour!, 30, accuracy: 0.01)
        XCTAssertEqual(f.exhaustAt!.timeIntervalSince(now), 100 * 60, accuracy: 1)
    }

    func testSlowBurnIsSafeUntilReset() {
        let hist = [QuotaPoint(at: now - 3600, used: 40), QuotaPoint(at: now, used: 42)]
        XCTAssertEqual(QuotaForecaster.forecast(window: window(used: 42, observed: now, reset: now + 3600), history: hist, now: now).kind, .safeUntilReset)
    }

    func testIdleStaleInsufficientExhausted() {
        let flat = [QuotaPoint(at: now - 3600, used: 40), QuotaPoint(at: now, used: 40)]
        XCTAssertEqual(QuotaForecaster.forecast(window: window(used: 40, observed: now, reset: now + 3600), history: flat, now: now).kind, .idle)
        XCTAssertEqual(QuotaForecaster.forecast(window: window(used: 40, observed: now - 3600, reset: now + 3600), history: [], now: now).kind, .staleData)
        XCTAssertEqual(QuotaForecaster.forecast(window: window(used: 40, observed: now, reset: now + 3600), history: [], now: now).kind, .insufficientData)
        XCTAssertEqual(QuotaForecaster.forecast(window: window(used: 100, observed: now, reset: now + 3600), history: [], now: now).kind, .exhausted)
    }

    func testPreviousWindowIgnoredAfterResetDrop() {
        // No reset time known (Claude Desktop history): a drop from 90 → 5 starts a new period.
        let hist = [QuotaPoint(at: now - 7200, used: 80), QuotaPoint(at: now - 5400, used: 90),
                    QuotaPoint(at: now - 3600, used: 5), QuotaPoint(at: now, used: 15)]
        let seg = QuotaForecaster.currentSegment(hist, resetsAt: nil, windowMinutes: nil)
        XCTAssertEqual(seg.map(\.used), [5, 15])
        let f = QuotaForecaster.forecast(window: window(used: 15, observed: now, reset: nil), history: hist, now: now)
        XCTAssertEqual(f.kind, .exhaustsAt)
        XCTAssertEqual(f.ratePerHour!, 10, accuracy: 0.01)
    }

    func testEnrichRecordsAndReadsBackHistory() throws {
        let store = try UsageStore(inMemory: ())
        let acc = AccountQuota(id: "a", family: .claude, identity: .init(), clients: [.claudeCode],
                               windows: [window(used: 30, observed: now, reset: now + 3600)], updatedAt: now)
        let seed = [UsageStore.QuotaSample(account: "a", window: "five_hour", at: now - 1800, used: 10, resetsAt: now + 3600, source: "claudeStatusLine")]
        let out = QuotaForecaster.enrich([acc], store: store, extraSamples: seed, now: now)
        XCTAssertEqual(out[0].windows[0].history?.map(\.used), [10, 30])
        // 10 → 30 % in 30 min = 40 pts/h; 70 % left needs 1 h 45 m, reset is in 1 h → lasts until reset.
        XCTAssertEqual(out[0].windows[0].forecast?.kind, .safeUntilReset)
        XCTAssertEqual(out[0].windows[0].forecast?.ratePerHour ?? 0, 40, accuracy: 0.01)
    }

    func testDownsampleKeepsEnds() {
        let pts = (0..<500).map { QuotaPoint(at: now + Double($0), used: Double($0) / 5) }
        let d = QuotaForecaster.downsample(pts, limit: 60)
        XCTAssertEqual(d.count, 60); XCTAssertEqual(d.first, pts.first); XCTAssertEqual(d.last, pts.last)
    }
}

final class AlertTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_796_500_000)

    func account(used: Double, observed: Date? = nil, reset: Date? = nil) -> AccountQuota {
        AccountQuota(id: "acc", family: .claude, identity: AccountIdentity(maskedEmail: "a***b@x.com"), clients: [.claudeCode],
                     windows: [QuotaWindow(id: "five_hour", label: "5 小时额度", usedPercent: used, resetsAt: reset ?? now + 3600,
                                           observedAt: observed ?? now, source: .claudeStatusLine)], updatedAt: now)
    }

    func testOncePerLevelPerPeriod() {
        var st: [String: String] = [:]
        var r = QuotaAlertPlanner.plan(accounts: [account(used: 60)], previous: st, now: now); st = r.state
        XCTAssertTrue(r.alerts.isEmpty)                                    // 40 % left: fine
        r = QuotaAlertPlanner.plan(accounts: [account(used: 75)], previous: st, now: now); st = r.state
        XCTAssertEqual(r.alerts.map(\.level), [.warning])
        r = QuotaAlertPlanner.plan(accounts: [account(used: 80)], previous: st, now: now); st = r.state
        XCTAssertTrue(r.alerts.isEmpty)                                    // still amber: no repeat
        r = QuotaAlertPlanner.plan(accounts: [account(used: 95)], previous: st, now: now); st = r.state
        XCTAssertEqual(r.alerts.map(\.level), [.critical])
        XCTAssertTrue(r.alerts[0].body.contains("剩余 5%"))
        // next window period (new reset time) may notify again
        r = QuotaAlertPlanner.plan(accounts: [account(used: 75, reset: now + 20000)], previous: st, now: now)
        XCTAssertEqual(r.alerts.map(\.level), [.warning])
    }

    func testStaleOrResetDataNeverNotifies() {
        XCTAssertTrue(QuotaAlertPlanner.plan(accounts: [account(used: 95, observed: now - 7200)], previous: [:], now: now).alerts.isEmpty)
        XCTAssertTrue(QuotaAlertPlanner.plan(accounts: [account(used: 95, observed: now - 600, reset: now - 60)], previous: [:], now: now).alerts.isEmpty)
    }
}

final class RangeTests: XCTestCase {
    func testCombinedUsageAndRecentActivityUseTheSameLocalDay() throws {
        let store = try UsageStore(inMemory: ())
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let now = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 12)))
        var claude = TokenCounts(); claude.input = 1_000_000; claude.requests = 1
        var codex = TokenCounts(); codex.cacheRead = 900; codex.output = 100; codex.reasoning = 60; codex.requests = 1
        try store.commit(events: [
            .init(dedupHash: 1, timestamp: now - 7200, family: .claude, model: "claude-opus-5-5", longContext: false, tokens: claude),
            .init(dedupHash: 2, timestamp: now - 3600, family: .codex, model: "fixture-unpriced", longContext: false, tokens: codex)
        ], file: nil)
        let query = UsageQuery(store: store, pricing: .bundled, calendar: cal)
        let combined = query.range(family: nil, from: now, to: now, granularity: .day)
        XCTAssertEqual(combined.tokens, claude + codex)
        XCTAssertEqual(combined.tokens.total, 1_001_000)
        XCTAssertEqual(combined.totalCostUSD, 4, accuracy: 1e-9)
        XCTAssertEqual(combined.unpricedModels, ["fixture-unpriced"])
        XCTAssertEqual(query.range(family: .codex, from: now, to: now, granularity: .day).tokens, codex)
        XCTAssertEqual(query.monthSummaries(family: nil, now: now).first?.tokens, 1_001_000)

        let activity = query.recentActivity(family: nil, now: now)
        XCTAssertEqual(activity.first?.key, "2026-09-14")
        XCTAssertEqual(activity.last?.key, "2026-12-11")
        XCTAssertEqual(activity.last?.tokens, combined.tokens)
        XCTAssertEqual(activity.filter { $0.tokens.total > 0 }.count, 1)
    }

    func testRepeatedLocalHourKeepsBothBuckets() throws {
        let store = try UsageStore(inMemory: ())
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-01T07:00:00Z"))
        var tokens = TokenCounts(); tokens.input = 1_000_000
        try store.commit(events: [
            .init(dedupHash: 1, timestamp: start + 3700, family: .claude, model: "claude-opus-5-5", longContext: false, tokens: tokens),
            .init(dedupHash: 2, timestamp: start + 7300, family: .claude, model: "claude-opus-5-5", longContext: false, tokens: tokens)
        ], file: nil)
        let query = UsageQuery(store: store, pricing: .bundled, calendar: cal)
        let report = query.range(family: .claude, from: start, to: start + 25 * 3600, granularity: .hour)
        XCTAssertEqual(report.buckets.count, 25)
        XCTAssertEqual(report.activeBuckets, 2)
        XCTAssertEqual(report.buckets[1].key, report.buckets[2].key)
        XCTAssertNotEqual(report.buckets[1].id, report.buckets[2].id)
        XCTAssertEqual(report.buckets.filter { $0.tokens.input > 0 }.map(\.tokens.input), [1_000_000, 1_000_000])
        XCTAssertEqual(report.totalCostUSD, 8, accuracy: 1e-9)
    }

    func testMonthlyChartStopsAtTodayWhenDaylightSavingStarts() throws {
        let store = try UsageStore(inMemory: ())
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12)))
        let query = UsageQuery(store: store, pricing: .bundled, calendar: calendar)
        let bill = query.billing(family: .claude, month: "2026-03", now: noon)
        XCTAssertEqual(bill.days.count, 8)
        XCTAssertEqual(bill.days.last?.day, "2026-03-08")
    }

    func testHourlyAndDailyBucketsZeroFilled() throws {
        let store = try UsageStore(inMemory: ())
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let day = cal.date(from: DateComponents(year: 2026, month: 12, day: 6))!
        var t = TokenCounts(); t.input = 1_000_000; t.requests = 1
        let ev = [UsageStore.Event(dedupHash: 1, timestamp: day.addingTimeInterval(9 * 3600 + 60), family: .claude, model: "claude-opus-5-5", longContext: false, tokens: t),
                  UsageStore.Event(dedupHash: 2, timestamp: day.addingTimeInterval(9 * 3600 + 120), family: .claude, model: "claude-opus-5-5", longContext: false, tokens: t),
                  UsageStore.Event(dedupHash: 3, timestamp: day.addingTimeInterval(-86400 + 3600), family: .claude, model: "claude-sonnet-5-5", longContext: false, tokens: t)]
        try store.commit(events: ev, file: nil)
        let q = UsageQuery(store: store, pricing: .bundled, calendar: cal)
        let hourly = q.range(family: .claude, from: day, to: day.addingTimeInterval(86400), granularity: .hour)
        XCTAssertEqual(hourly.buckets.count, 24)
        XCTAssertEqual(hourly.buckets[9].tokens.input, 2_000_000)
        XCTAssertEqual(hourly.buckets[9].key, "2026-12-06T09")
        XCTAssertEqual(hourly.activeBuckets, 1)
        XCTAssertEqual(hourly.totalCostUSD, 8.0, accuracy: 1e-9)          // 2M input × $4
        XCTAssertEqual(hourly.peak?.key, "2026-12-06T09")
        let daily = q.range(family: .claude, from: day.addingTimeInterval(-6 * 86400), to: day.addingTimeInterval(86400), granularity: .day)
        XCTAssertEqual(daily.buckets.count, 7)
        XCTAssertEqual(daily.activeBuckets, 2)
        XCTAssertEqual(daily.byModel.map(\.model), ["opus-5-5", "sonnet-5-5"])
        XCTAssertEqual(daily.averagePerActiveUSD, (8.0 + 2.0) / 2, accuracy: 1e-9)
    }
}
