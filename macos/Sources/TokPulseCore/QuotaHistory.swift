import Foundation

/// Quota history, burn-rate forecasts and low-quota alerts. Everything here works only from real
/// observations (status line captures, Claude Desktop's own local samples, Codex app-server / logs);
/// nothing is extrapolated from token counts.
public enum QuotaForecaster {
    struct Profile { let lookback: TimeInterval; let minSpan: TimeInterval; let staleAfter: TimeInterval; let historySpan: TimeInterval }

    static func profile(windowId: String, minutes: Int?) -> Profile {
        let m = minutes ?? QuotaLabels.claudeMinutes(windowId) ?? 300
        if m <= 600 {   // 5-hour style windows
            return Profile(lookback: 90 * 60, minSpan: 10 * 60, staleAfter: 30 * 60, historySpan: TimeInterval(m) * 60)
        }
        // weekly style windows
        return Profile(lookback: 24 * 3600, minSpan: 3600, staleAfter: 6 * 3600, historySpan: 7 * 86400)
    }

    /// Points that belong to the current window period: after `resetsAt - window` when known, otherwise
    /// after the last clear drop (a reset shows up as used% falling by ≥ 5 points).
    public static func currentSegment(_ points: [QuotaPoint], resetsAt: Date?, windowMinutes: Int?) -> [QuotaPoint] {
        let sorted = points.sorted { $0.at < $1.at }
        if let r = resetsAt, let m = windowMinutes {
            let start = r.addingTimeInterval(-TimeInterval(m) * 60)
            return sorted.filter { $0.at >= start && $0.at <= r }
        }
        var startIndex = 0
        if sorted.count > 1 {
            for i in 1..<sorted.count where sorted[i].used < sorted[i - 1].used - 5 { startIndex = i }
        }
        return Array(sorted[startIndex...])
    }

    public static func forecast(window w: QuotaWindow, history: [QuotaPoint], now: Date = Date()) -> QuotaForecast {
        let p = profile(windowId: w.id, minutes: w.windowMinutes)
        var pts = history
        if !pts.contains(where: { abs($0.at.timeIntervalSince(w.observedAt)) < 1 }) { pts.append(QuotaPoint(at: w.observedAt, used: w.usedPercent)) }
        let segment = currentSegment(pts, resetsAt: w.resetsAt, windowMinutes: w.windowMinutes)
        guard let last = segment.last else { return QuotaForecast(kind: .insufficientData) }
        if last.used >= 99.5 { return QuotaForecast(kind: .exhausted, exhaustAt: last.at) }
        if now.timeIntervalSince(last.at) > p.staleAfter || w.isAwaitingUpdate(now: now) { return QuotaForecast(kind: .staleData) }
        let recent = segment.filter { last.at.timeIntervalSince($0.at) <= p.lookback }
        guard recent.count >= 2, let first = recent.first, last.at.timeIntervalSince(first.at) >= p.minSpan else {
            return QuotaForecast(kind: .insufficientData)
        }
        // Least-squares slope in percentage points per hour.
        let xs = recent.map { $0.at.timeIntervalSince(first.at) / 3600 }, ys = recent.map(\.used)
        let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
        var num = 0.0, den = 0.0
        for (x, y) in zip(xs, ys) { num += (x - mx) * (y - my); den += (x - mx) * (x - mx) }
        let basis = Int(last.at.timeIntervalSince(first.at) / 60)
        guard den > 0 else { return QuotaForecast(kind: .insufficientData) }
        let slope = num / den
        if slope < 0.05 { return QuotaForecast(kind: .idle, ratePerHour: max(0, slope), basisMinutes: basis) }
        let eta = last.at.addingTimeInterval((100 - last.used) / slope * 3600)
        if let r = w.resetsAt {
            return QuotaForecast(kind: eta < r ? .exhaustsBeforeReset : .safeUntilReset, ratePerHour: slope, exhaustAt: eta, basisMinutes: basis)
        }
        return QuotaForecast(kind: .exhaustsAt, ratePerHour: slope, exhaustAt: eta, basisMinutes: basis)
    }

    /// Keeps at most `limit` points, evenly spaced, always including the last one.
    public static func downsample(_ points: [QuotaPoint], limit: Int = 60) -> [QuotaPoint] {
        guard points.count > limit else { return points }
        let step = Double(points.count - 1) / Double(limit - 1)
        return (0..<limit).map { points[Int((Double($0) * step).rounded())] }
    }

    /// Attaches sparkline history + forecast to every window of every account, recording new
    /// observations first so history survives restarts.
    public static func enrich(_ accounts: [AccountQuota], store: UsageStore?, extraSamples: [UsageStore.QuotaSample] = [],
                              now: Date = Date()) -> [AccountQuota] {
        var samples = extraSamples
        for a in accounts {
            for w in a.windows {
                samples.append(.init(account: a.id, window: w.id, at: w.observedAt, used: w.usedPercent, resetsAt: w.resetsAt, source: w.source.rawValue))
            }
        }
        store?.recordQuota(samples)
        return accounts.map { a in
            var a = a
            a.windows = a.windows.map { w in
                var w = w
                let p = profile(windowId: w.id, minutes: w.windowMinutes)
                let hist = (store?.quotaHistory(account: a.id, window: w.id, since: now.addingTimeInterval(-p.historySpan)) ?? [])
                    .map { QuotaPoint(at: $0.at, used: $0.used) }
                w.history = downsample(hist)
                w.forecast = forecast(window: w, history: hist, now: now)
                return w
            }
            return a
        }
    }
}

// MARK: - Low-quota notifications

public struct QuotaAlert: Equatable, Sendable {
    public var key: String
    public var level: HealthLevel
    public var title: String
    public var body: String
}

/// Decides which notifications to post. A window notifies once per level per reset period
/// (amber, then red), only from reliable data (fresh, not past its reset). API modes never notify.
public enum QuotaAlertPlanner {
    public static func plan(accounts: [AccountQuota], previous: [String: String], now: Date = Date(),
                            warningBelow: Double = 30, criticalBelow: Double = 10) -> (alerts: [QuotaAlert], state: [String: String]) {
        var state = previous
        var alerts: [QuotaAlert] = []
        for a in accounts {
            for w in a.windows where !w.isAwaitingUpdate(now: now) && now.timeIntervalSince(w.observedAt) < 3600 {
                let level = HealthLevel.forRemaining(w.remainingPercent, warningBelow: warningBelow, criticalBelow: criticalBelow)
                guard level == .warning || level == .critical else { continue }
                let period = w.resetsAt.map { String(Int($0.timeIntervalSince1970)) } ?? dayKey(now)
                let key = "\(a.id)|\(w.id)|\(period)"
                let before = state[key].flatMap(HealthLevel.init(rawValue:)) ?? .unknown
                guard level > before else { continue }
                state[key] = level.rawValue
                var body = "\(a.displayTitle) · \(w.label)剩余 \(Int(w.remainingPercent.rounded()))%"
                if let r = w.resetsAt { body += "，\(Self.relative(r, now: now))重置" }
                if let f = w.forecast, f.kind == .exhaustsBeforeReset, let eta = f.exhaustAt { body += "。按当前速度约 \(Self.relative(eta, now: now))用完" }
                alerts.append(QuotaAlert(key: key, level: level, title: level == .critical ? "额度即将耗尽" : "额度偏低", body: body))
            }
        }
        // keep the state small
        if state.count > 300 { state = Dictionary(uniqueKeysWithValues: state.sorted { $0.key > $1.key }.prefix(200).map { ($0.key, $0.value) }) }
        return (alerts, state)
    }

    static func dayKey(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f.string(from: d)
    }

    static func relative(_ d: Date, now: Date) -> String {
        let s = Int(d.timeIntervalSince(now))
        if s <= 60 { return "即将" }
        let h = s / 3600, m = (s % 3600) / 60
        if h >= 24 { return "\(h / 24) 天 \(h % 24) 小时后" }
        return h > 0 ? "\(h) 小时 \(m) 分后" : "\(m) 分钟后"
    }
}
