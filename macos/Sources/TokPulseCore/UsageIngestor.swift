import Foundation

/// Incremental ingestion of Claude Code / Codex JSONL logs into UsageStore.
/// Each file is read from its last committed byte offset; unchanged files are skipped by
/// (inode, size); the whole history is scanned only once.
public final class UsageIngestor: @unchecked Sendable {
    public struct Root: Hashable, Sendable {
        public var family: ProviderFamily
        public var dir: URL
        public init(family: ProviderFamily, dir: URL) { self.family = family; self.dir = dir }
    }

    public struct Result: Sendable {
        public var filesRead = 0
        public var eventsAccepted = 0
        public var bytesRead: Int64 = 0
    }

    private let store: UsageStore
    private let pricing: PricingTable
    private let queue = DispatchQueue(label: "tokpulse.ingest", qos: .utility)
    private let lock = NSLock()
    private var _codexRateLimits: CodexRateLimitObservation?

    public init(store: UsageStore, pricing: PricingTable) {
        self.store = store; self.pricing = pricing
    }

    /// Most recent non-null `rate_limits` seen in Codex session logs.
    public var latestCodexRateLimits: CodexRateLimitObservation? {
        lock.lock(); defer { lock.unlock() }; return _codexRateLimits
    }

    public static func defaultRoots(paths: TokPulsePaths, claudeConfigDirs: [URL], codexHome: URL) -> [Root] {
        var roots: [Root] = []
        var seen = Set<String>()
        var claudeDirs = claudeConfigDirs
        claudeDirs.append(paths.home.appendingPathComponent(".config/claude"))
        for d in claudeDirs {
            let p = d.appendingPathComponent("projects", isDirectory: true)
            let key = p.standardizedFileURL.resolvingSymlinksInPath().path
            if seen.insert(key).inserted, FileManager.default.fileExists(atPath: p.path) { roots.append(Root(family: .claude, dir: p)) }
        }
        for sub in ["sessions", "archived_sessions"] {
            let p = codexHome.appendingPathComponent(sub, isDirectory: true)
            if FileManager.default.fileExists(atPath: p.path) { roots.append(Root(family: .codex, dir: p)) }
        }
        return roots
    }

    // MARK: scanning

    public func scan(roots: [Root]) -> Result {
        var files: [(URL, ProviderFamily)] = []
        for r in roots {
            guard let en = FileManager.default.enumerator(at: r.dir, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
            for case let u as URL in en where u.pathExtension == "jsonl" { files.append((u, r.family)) }
        }
        files.sort { $0.0.path < $1.0.path }
        var total = Result()
        for (u, fam) in files {
            let r = autoreleasepool { ingest(file: u, family: fam) }
            total.filesRead += r.filesRead; total.eventsAccepted += r.eventsAccepted; total.bytesRead += r.bytesRead
        }
        return total
    }

    /// Ingest specific paths reported by the file watcher.
    public func ingest(changed paths: [String], roots: [Root]) -> Result {
        var total = Result()
        for p in Set(paths).sorted() where p.hasSuffix(".jsonl") {
            guard let root = roots.first(where: { p.hasPrefix($0.dir.path + "/") }) else { continue }
            let r = autoreleasepool { ingest(file: URL(fileURLWithPath: p), family: root.family) }
            total.filesRead += r.filesRead; total.eventsAccepted += r.eventsAccepted; total.bytesRead += r.bytesRead
        }
        return total
    }

    private func fileIdentity(_ url: URL) -> (inode: Int64, size: Int64)? {
        var st = stat()
        guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return (Int64(st.st_ino), Int64(st.st_size))
    }

    public func ingest(file url: URL, family: ProviderFamily) -> Result {
        var result = Result()
        guard let id = fileIdentity(url) else { return result }
        let path = url.path
        let rec = store.fileRecord(path)
        var offset: Int64 = 0
        var codexState = CodexFileState()
        if let rec, rec.inode == id.inode, rec.offset <= id.size {
            if rec.size == id.size && rec.offset == id.size { return result } // unchanged
            offset = rec.offset
            if family == .codex, let s = rec.state, let d = s.data(using: .utf8),
               let st = try? JSONDecoder().decode(CodexFileState.self, from: d) { codexState = st }
        }
        // else: new, replaced or truncated file → read from the start (dedup keys prevent double counting)

        var events: [UsageStore.Event] = []
        let sessionFallback = url.deletingPathExtension().lastPathComponent
        var latestRL: CodexRateLimitObservation?
        let prefilters = family == .claude ? [ClaudeLineParser.prefilter] : CodexLineParser.prefilters
        let consumed = JSONLTailReader.read(url: url, from: offset, prefilters: prefilters) { line in
            switch family {
            case .claude:
                if let p = ClaudeLineParser.parse(line, sessionFallback: sessionFallback, pricing: pricing) { events.append(p.event) }
            case .codex:
                for o in CodexLineParser.parse(line, state: &codexState, pricing: pricing) {
                    switch o {
                    case .usage(let p): events.append(p.event)
                    case .rateLimits(let r): if latestRL == nil || r.observedAt > latestRL!.observedAt { latestRL = r }
                    }
                }
            default: break
            }
        }
        var stateJSON: String?
        if family == .codex, let d = try? JSONEncoder().encode(codexState) { stateJSON = String(data: d, encoding: .utf8) }
        let newRec = UsageStore.FileRecord(path: path, family: family, size: id.size, offset: consumed, inode: id.inode, state: stateJSON)
        result.eventsAccepted = (try? store.commit(events: events, file: newRec)) ?? 0
        result.filesRead = 1
        result.bytesRead = consumed - offset
        if let latestRL {
            lock.lock()
            if _codexRateLimits == nil || latestRL.observedAt > _codexRateLimits!.observedAt { _codexRateLimits = latestRL }
            lock.unlock()
        }
        return result
    }
}

// MARK: - Queries

public struct UsageQuery: Sendable {
    public let store: UsageStore
    public let pricing: PricingTable
    public var calendar: Calendar

    public init(store: UsageStore, pricing: PricingTable, calendar: Calendar = .current) {
        self.store = store; self.pricing = pricing; self.calendar = calendar
    }

    func cost(_ r: UsageStore.Row) -> Double? {
        var model = r.model
        var mult = 1.0
        if model.hasSuffix("-fast") {
            model.removeLast(5)
            mult = pricing.price(for: model)?.fastMultiplier ?? 1
        }
        return pricing.cost(model: model, tokens: r.tokens, longContext: r.long).map { $0 * mult }
    }

    public static func displayModel(_ raw: String) -> String {
        let fast = raw.hasSuffix("-fast")
        var n = PricingTable.normalize(fast ? String(raw.dropLast(5)) : raw)
        if n.hasPrefix("claude-") { n.removeFirst(7) }
        return fast ? n + " (fast)" : n
    }

    public func todayTokens(now: Date = .now) -> Int64 {
        let start = calendar.startOfDay(for: now)
        return store.rows(family: nil, from: start, to: now.addingTimeInterval(3600))
            .reduce(0) { sum, row in
                sum + (TimeInterval(row.hour) >= start.timeIntervalSince1970 ? row.tokens.total : 0)
            }
    }

    public func summary(family: ProviderFamily, now: Date = Date()) -> UsageSummary {
        var s = UsageSummary(family: family)
        let start = calendar.startOfDay(for: now)
        var byModel: [String: (TokenCounts, Double)] = [:]
        var unpriced = Set<String>()
        for r in store.rows(family: family, from: start, to: now.addingTimeInterval(3600)) {
            // Hour buckets are UTC hours; for non-whole-hour time zones the first bucket can straddle midnight.
            guard Date(timeIntervalSince1970: TimeInterval(r.hour)) >= start.addingTimeInterval(-1) else { continue }
            s.today = s.today + r.tokens
            let c = cost(r)
            if c == nil { unpriced.insert(Self.displayModel(r.model)) }
            let key = Self.displayModel(r.model)
            let prev = byModel[key] ?? (TokenCounts(), 0)
            byModel[key] = (prev.0 + r.tokens, prev.1 + (c ?? 0))
            s.todayCostUSD += c ?? 0
            s.lastEventAt = Date(timeIntervalSince1970: TimeInterval(r.hour))
        }
        s.todayByModel = byModel.map { ModelUsage(model: $0.key, tokens: $0.value.0, costUSD: $0.value.1) }
            .sorted { $0.tokens.total > $1.tokens.total }
        s.unpricedModels = unpriced.sorted()
        return s
    }

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f
    }()
    static let monthFormatter: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM"; return f
    }()

    public func monthStart(_ month: String) -> Date? {
        let f = Self.monthFormatter; f.timeZone = calendar.timeZone
        return f.date(from: month)
    }

    public func billing(family: ProviderFamily, month: String, now: Date = Date()) -> MonthBilling {
        let df = Self.dayFormatter; df.timeZone = calendar.timeZone
        let start = monthStart(month) ?? calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .month, value: 1, to: start) ?? now
        var days: [String: (TokenCounts, Double)] = [:]
        var tokens = TokenCounts()
        for r in store.rows(family: family, from: start, to: end) {
            let d = Date(timeIntervalSince1970: TimeInterval(r.hour))
            guard d >= start, d < end else { continue }
            let key = df.string(from: d)
            let c = cost(r) ?? 0
            let prev = days[key] ?? (TokenCounts(), 0)
            days[key] = (prev.0 + r.tokens, prev.1 + c)
            tokens = tokens + r.tokens
        }
        // Fill every day of the month up to today so the chart has a stable x axis.
        var list: [DayUsage] = []
        var d = start
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        let last = min(end, tomorrow)
        while d < last {
            let key = df.string(from: d)
            let v = days[key] ?? (TokenCounts(), 0)
            list.append(DayUsage(day: key, tokens: v.0, costUSD: v.1))
            d = calendar.date(byAdding: .day, value: 1, to: d) ?? last
        }
        let total = list.reduce(0) { $0 + $1.costUSD }
        let activeDays = list.filter { $0.tokens.total > 0 }.count
        let peak = list.max { $0.costUSD < $1.costUSD }
        return MonthBilling(family: family, month: month, days: list, totalCostUSD: total,
                            averageDailyCostUSD: total / Double(max(1, activeDays)), activeDays: activeDays,
                            peakDay: (peak?.costUSD ?? 0) > 0 ? peak : nil, tokens: tokens)
    }

    public func monthSummaries(family: ProviderFamily?, now: Date = Date(), months: Int = 12) -> [MonthSummary] {
        let mf = Self.monthFormatter; mf.timeZone = calendar.timeZone
        let thisMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
        guard let from = calendar.date(byAdding: .month, value: -(months - 1), to: thisMonth) else { return [] }
        var agg: [String: (Double, Int64)] = [:]
        for r in store.rows(family: family, from: from, to: now.addingTimeInterval(3600)) {
            let key = mf.string(from: Date(timeIntervalSince1970: TimeInterval(r.hour)))
            let prev = agg[key] ?? (0, 0)
            agg[key] = (prev.0 + (cost(r) ?? 0), prev.1 + r.tokens.total)
        }
        return agg.map { MonthSummary(month: $0.key, costUSD: $0.value.0, tokens: $0.value.1) }.sorted { $0.month > $1.month }
    }

    /// Arbitrary time range bucketed by local hour or local day. Every bucket in the range is present
    /// (zero-filled) so charts have a stable axis. Hour buckets are capped at 96, day buckets at 400.
    public func range(family: ProviderFamily?, from: Date, to: Date, granularity: UsageGranularity) -> RangeReport {
        func bucketStart(_ date: Date) -> Date {
            if granularity == .day { return calendar.startOfDay(for: date) }
            return calendar.dateInterval(of: .hour, for: date)?.start ?? date
        }
        let start = bucketStart(from)
        let step: Calendar.Component = granularity == .day ? .day : .hour
        let cap = granularity == .day ? 400 : 96
        let end = min(max(to, start.addingTimeInterval(1)), calendar.date(byAdding: step, value: cap, to: start) ?? to)
        let keyFmt = DateFormatter(); keyFmt.locale = Locale(identifier: "en_US_POSIX"); keyFmt.timeZone = calendar.timeZone
        keyFmt.dateFormat = granularity == .day ? "yyyy-MM-dd" : "yyyy-MM-dd'T'HH"
        // Group by the instant. Both occurrences of a repeated local hour have their own bucket.
        var agg: [Date: (TokenCounts, Double)] = [:]
        var byModel: [String: (TokenCounts, Double)] = [:]
        var unpriced = Set<String>()
        var tokens = TokenCounts()
        for r in store.rows(family: family, from: start, to: end) {
            let d = Date(timeIntervalSince1970: TimeInterval(r.hour))
            guard d >= start, d < end else { continue }
            let price = cost(r)
            let c = price ?? 0
            let k = bucketStart(d)
            let prev = agg[k] ?? (TokenCounts(), 0); agg[k] = (prev.0 + r.tokens, prev.1 + c)
            let mk = Self.displayModel(r.model)
            if price == nil { unpriced.insert(mk) }
            let pm = byModel[mk] ?? (TokenCounts(), 0); byModel[mk] = (pm.0 + r.tokens, pm.1 + c)
            tokens = tokens + r.tokens
        }
        var buckets: [UsageBucket] = []
        var t = start
        while t < end && buckets.count < cap {
            let k = keyFmt.string(from: t)
            let v = agg[t] ?? (TokenCounts(), 0)
            buckets.append(UsageBucket(key: k, start: t, tokens: v.0, costUSD: v.1))
            t = calendar.date(byAdding: step, value: 1, to: t) ?? end
        }
        let total = buckets.reduce(0) { $0 + $1.costUSD }
        let active = buckets.filter { $0.tokens.total > 0 }.count
        let peak = buckets.max { $0.costUSD < $1.costUSD }
        return RangeReport(family: family, from: start, to: end, granularity: granularity, buckets: buckets, totalCostUSD: total,
                           tokens: tokens, activeBuckets: active, averagePerActiveUSD: total / Double(max(1, active)),
                           peak: (peak?.costUSD ?? 0) > 0 ? peak : nil,
                           byModel: byModel.map { ModelUsage(model: $0.key, tokens: $0.value.0, costUSD: $0.value.1) }
                               .sorted { $0.costUSD > $1.costUSD },
                           unpricedModels: unpriced.sorted())
    }

    /// The current Monday-based week and the preceding 12 weeks, through today.
    public func recentActivity(family: ProviderFamily?, now: Date = Date()) -> [UsageBucket] {
        let today = calendar.startOfDay(for: now)
        let daysSinceMonday = (calendar.component(.weekday, from: today) + 5) % 7
        let start = calendar.date(byAdding: .day, value: -84 - daysSinceMonday, to: today) ?? today
        return range(family: family, from: start, to: max(now, today.addingTimeInterval(1)), granularity: .day).buckets
    }

    public func currentMonth(now: Date = Date()) -> String {
        let mf = Self.monthFormatter; mf.timeZone = calendar.timeZone
        return mf.string(from: now)
    }
}
