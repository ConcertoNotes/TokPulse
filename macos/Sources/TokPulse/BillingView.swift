import SwiftUI
import Charts
import TokPulseCore

enum BillingRange: String, CaseIterable, Identifiable {
    case today = "今日", week = "7 天", month30 = "30 天", calendarMonth = "按月", custom = "自定义"
    var id: String { rawValue }
}

struct BillingView: View {
    let engine: MonitorEngine
    let family: ProviderFamily
    @State private var range: BillingRange = BillingRange(rawValue: ProcessInfo.processInfo.environment["TOKPULSE_RANGE"] ?? "") ?? .calendarMonth

    var body: some View {
        VStack(spacing: 9) {
            RangePills(selection: $range)
            switch range {
            case .calendarMonth: MonthBillingSection(engine: engine, family: family)
            default: RangeBillingSection(engine: engine, family: family, range: range)
            }
        }
    }
}

struct RangePills: View {
    @Binding var selection: BillingRange
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        HStack(spacing: 2) {
            ForEach(BillingRange.allCases) { r in
                Button { selection = r } label: {
                    Text(r.rawValue)
                        .font(.system(size: 11, weight: selection == r ? .semibold : .regular))
                        .foregroundStyle(selection == r ? Theme.coralDeep : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(selection == r ? (scheme == .dark ? Color.white.opacity(0.14) : Color.white.opacity(0.85)) : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.05)))
    }
}

// MARK: - Calendar month

struct MonthBillingSection: View {
    let engine: MonitorEngine
    let family: ProviderFamily
    @State private var month: String = UsageQuery.monthString(Date())
    @State private var data: MonthBilling?
    @State private var history: [MonthSummary] = []
    @State private var expanded = false

    private var isCurrentMonth: Bool { month >= UsageQuery.monthString(Date()) }

    var body: some View {
        VStack(spacing: 9) {
            HeroCard(title: {
                HStack(spacing: 8) {
                    Button { shift(-1) } label: { Image(systemName: "chevron.left") }.buttonStyle(.plain)
                    Text("\(Fmt.monthTitle(month)) · 花费")
                    Button { shift(1) } label: { Image(systemName: "chevron.right") }.buttonStyle(.plain)
                        .disabled(isCurrentMonth).opacity(isCurrentMonth ? 0.3 : 1)
                }
            }, amount: data?.totalCostUSD ?? 0,
            tiles: [("日均", Fmt.usd(data?.averageDailyCostUSD ?? 0)), ("活跃天数", "\(data?.activeDays ?? 0) 天"),
                    ("最高一天", data?.peakDay.map { Fmt.usd($0.costUSD) } ?? "—")],
            caption: "按 API 标价折算 · \(Fmt.tokens(data?.tokens.total ?? 0)) tokens")
            CostChart(title: "每日花费", points: (data?.days ?? []).map { (Double(Int($0.day.suffix(2)) ?? 0), $0.costUSD) },
                      domain: 0.5...Double(daysInMonth) + 2.5,
                      xLabels: [1, 8, 15, 22, 29].filter { $0 <= daysInMonth }.map { (Double($0), "\($0)日") })
            DetailList(title: "每日明细", rows: (data?.days ?? []).filter { $0.tokens.total > 0 }.reversed()
                .map { DetailRow(id: $0.day, label: Fmt.dayLabel($0.day), tokens: $0.tokens.total, cost: $0.costUSD) }, expanded: $expanded)
            summaryCard
        }
        .onAppear(perform: load)
        .onChange(of: family) { load() }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("每月汇总").font(.system(size: 12.5, weight: .semibold))
            if history.isEmpty { Text("暂无历史").font(.system(size: 12)).foregroundStyle(.secondary) }
            VStack(spacing: 2) {
                ForEach(history.prefix(3)) { m in
                    Button { month = m.month; expanded = false; load() } label: {
                        HStack {
                            Text(Fmt.monthTitle(m.month)).font(.system(size: 11.5, weight: m.month == month ? .semibold : .medium))
                            Spacer()
                            Text(Fmt.tokens(m.tokens)).font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary)
                            Text(Fmt.usd(m.costUSD)).font(.system(size: 11.5, weight: .semibold, design: .rounded)).foregroundStyle(Theme.coral)
                                .frame(width: 70, alignment: .trailing)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(m.month == month ? Color.white.opacity(0.75) : Color.clear)
                            .shadow(color: .black.opacity(m.month == month ? 0.05 : 0), radius: 3, y: 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .card()
    }

    private var daysInMonth: Int {
        guard let d = UsageQuery.monthDate(month) else { return 31 }
        return Calendar.current.range(of: .day, in: .month, for: d)?.count ?? 31
    }
    private func shift(_ by: Int) {
        guard let d = UsageQuery.monthDate(month), let n = Calendar.current.date(byAdding: .month, value: by, to: d) else { return }
        month = UsageQuery.monthString(n); expanded = false; load()
    }
    private func load() { engine.billing(family: family, month: month) { r in data = r?.0; history = r?.1 ?? [] } }
}

// MARK: - Today (hourly) / 7 days / 30 days / custom

struct RangeBillingSection: View {
    let engine: MonitorEngine
    let family: ProviderFamily
    let range: BillingRange
    @State private var report: RangeReport?
    @State private var expanded = false
    @State private var customFrom = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: Date()))!
    @State private var customTo = Date()

    var body: some View {
        VStack(spacing: 9) {
            if range == .custom { customPicker }
            HeroCard(title: { Text("\(title) · 花费") }, amount: report?.totalCostUSD ?? 0, tiles: tiles,
                     caption: "按 API 标价折算 · \(Fmt.tokens(report?.tokens.total ?? 0)) tokens · \(report?.tokens.requests ?? 0) 次请求")
            CostChart(title: hourly ? "每小时花费" : "每日花费", points: chartPoints, domain: chartDomain, xLabels: xLabels)
            if let models = report?.byModel, !models.isEmpty { modelCard(models) }
            DetailList(title: hourly ? "时段明细" : "每日明细", rows: detailRows, expanded: $expanded)
        }
        .onAppear(perform: load)
        .onChange(of: family) { load() }
        .onChange(of: range) { expanded = false; load() }
        .onChange(of: customFrom) { load() }
        .onChange(of: customTo) { load() }
    }

    private var hourly: Bool { report?.granularity == .hour }

    private var title: String {
        switch range {
        case .today: return "今日"
        case .week: return "近 7 天"
        case .month30: return "近 30 天"
        default:
            let f = DateFormatter(); f.dateFormat = "M/d"
            return "\(f.string(from: customFrom)) – \(f.string(from: customTo))"
        }
    }

    private var tiles: [(String, String)] {
        guard let r = report else { return [("—", "—"), ("—", "—"), ("—", "—")] }
        if hourly {
            return [("活跃时段", "\(r.activeBuckets) 小时"), ("时均", Fmt.usd(r.averagePerActiveUSD)),
                    ("最高时段", r.peak.map { "\(hourLabel($0.start)) \(Fmt.usd($0.costUSD))" } ?? "—")]
        }
        return [("日均", Fmt.usd(r.averagePerActiveUSD)), ("活跃天数", "\(r.activeBuckets) 天"),
                ("最高一天", r.peak.map { Fmt.usd($0.costUSD) } ?? "—")]
    }

    private var chartPoints: [(Double, Double)] {
        (report?.buckets ?? []).enumerated().map { (Double($0.offset), $0.element.costUSD) }
    }
    private var chartDomain: ClosedRange<Double> {
        let n = Double(max(1, report?.buckets.count ?? 1))
        return -0.5...(n - 0.5 + max(1.5, n * 0.06))
    }
    private var xLabels: [(Double, String)] {
        guard let b = report?.buckets, !b.isEmpty else { return [] }
        let f = DateFormatter(); f.dateFormat = hourly ? "H时" : "M/d"
        // Keep the last label away from the trailing axis so it is never clipped.
        let idx = hourly ? Array(stride(from: 0, to: b.count, by: max(1, b.count / 4))) : [0, b.count / 3, (2 * b.count) / 3]
        return Array(Set(idx)).sorted().map { (Double($0), f.string(from: b[$0].start)) }
    }

    private var detailRows: [DetailRow] {
        (report?.buckets ?? []).filter { $0.tokens.total > 0 }.reversed().map {
            DetailRow(id: $0.key,
                      label: hourly ? "\(dayPrefix($0.start))\(hourLabel($0.start))–\(hourLabel($0.start.addingTimeInterval(3600)))" : Fmt.dayLabel($0.key),
                      tokens: $0.tokens.total, cost: $0.costUSD)
        }
    }

    private func hourLabel(_ d: Date) -> String { let f = DateFormatter(); f.dateFormat = "HH:00"; return f.string(from: d) }
    private func dayPrefix(_ d: Date) -> String {
        guard range == .custom else { return "" }
        let f = DateFormatter(); f.dateFormat = "M/d "; return f.string(from: d)
    }

    private func modelCard(_ models: [ModelUsage]) -> some View {
        let total = max(1, models.reduce(Int64(0)) { $0 + $1.tokens.total })
        return VStack(alignment: .leading, spacing: 6) {
            Text("模型分布").font(.system(size: 12.5, weight: .semibold))
            ForEach(models.prefix(3)) { ModelRow(model: $0, total: total) }
        }
        .padding(12)
        .card()
    }

    private var customPicker: some View {
        HStack(spacing: 6) {
            DatePicker("", selection: $customFrom, in: ...customTo, displayedComponents: .date).labelsHidden()
            Text("至").font(.system(size: 11)).foregroundStyle(.secondary)
            DatePicker("", selection: $customTo, in: customFrom...Date(), displayedComponents: .date).labelsHidden()
            Spacer(minLength: 0)
            Text(customHint).font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .datePickerStyle(.field)
        .controlSize(.small)
        .padding(10)
        .card()
    }

    private var customHint: String {
        Calendar.current.dateComponents([.day], from: customFrom, to: customTo).day ?? 0 <= 1 ? "按小时" : "按天"
    }

    private func load() {
        let cal = Calendar.current
        let now = Date()
        var from: Date, to: Date, g: UsageGranularity
        switch range {
        case .today: from = cal.startOfDay(for: now); to = now; g = .hour
        case .week: from = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: now))!; to = now; g = .day
        case .month30: from = cal.date(byAdding: .day, value: -29, to: cal.startOfDay(for: now))!; to = now; g = .day
        default:
            from = cal.startOfDay(for: customFrom)
            to = min(now, cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: customTo))!)
            if let maxFrom = cal.date(byAdding: .day, value: -366, to: to), from < maxFrom { from = maxFrom }   // ≤ 1 year
            g = to.timeIntervalSince(from) <= 2 * 86400 ? .hour : .day                                        // ≤ 2 days → hourly
        }
        engine.range(family: family, from: from, to: to, granularity: g) { report = $0 }
    }
}

// MARK: - shared pieces

struct HeroCard<Title: View>: View {
    @ViewBuilder var title: () -> Title
    let amount: Double
    let tiles: [(String, String)]
    let caption: String
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            title().font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            Text(Fmt.usd(amount))
                .font(.system(size: 26, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.coral)
                .contentTransition(.numericText())
            HStack(spacing: 6) { ForEach(tiles.indices, id: \.self) { StatTile(title: tiles[$0].0, value: tiles[$0].1) } }
            Text(caption).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.85)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(tint: Theme.coral)
    }
}

struct CostChart: View {
    let title: String
    let points: [(Double, Double)]
    let domain: ClosedRange<Double>
    let xLabels: [(Double, String)]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12.5, weight: .semibold))
            Chart(points.indices, id: \.self) { i in
                BarMark(x: .value("x", points[i].0), y: .value("费用", points[i].1), width: .fixed(points.count > 40 ? 3 : 5))
                    .foregroundStyle(LinearGradient(colors: [Theme.coral.opacity(0.85), Theme.coral.opacity(0.45)], startPoint: .top, endPoint: .bottom))
                    .cornerRadius(2)
            }
            .chartXScale(domain: domain)
            .chartXAxis {
                AxisMarks(values: xLabels.map(\.0)) { v in
                    AxisValueLabel { if let x = v.as(Double.self), let l = xLabels.first(where: { $0.0 == x })?.1 { Text(l).font(.system(size: 10)) } }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3])).foregroundStyle(Color.primary.opacity(0.12))
                    AxisValueLabel { if let d = v.as(Double.self) { Text(d > 0 && d < 10 ? String(format: "$%.1f", d) : "$\(Int(d))").font(.system(size: 10)) } }
                }
            }
            .frame(height: 84)
        }
        .padding(12)
        .card()
    }
}

struct DetailRow: Identifiable { let id: String; let label: String; let tokens: Int64; let cost: Double }

struct DetailList: View {
    let title: String
    let rows: [DetailRow]
    @Binding var expanded: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12.5, weight: .semibold))
            if rows.isEmpty { Text("这段时间暂无用量").font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.vertical, 4) }
            VStack(spacing: 2) {
                ForEach(Array((expanded ? rows : Array(rows.prefix(4))).enumerated()), id: \.element.id) { i, r in
                    HStack {
                        Text(r.label).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
                        Spacer()
                        Text(Fmt.tokens(r.tokens)).font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary).frame(width: 60, alignment: .trailing)
                        Text(Fmt.usd(r.cost)).font(.system(size: 11.5, weight: .semibold, design: .rounded)).foregroundStyle(Theme.coral).frame(width: 64, alignment: .trailing)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(i % 2 == 0 ? 0.55 : 0.0)))
                }
            }
            if rows.count > 4 {
                Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                    HStack(spacing: 4) {
                        Text(expanded ? "收起明细" : "展开全部 \(rows.count) 项")
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    }
                    .font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.coralDeep)
                    .frame(maxWidth: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .padding(12)
        .card()
    }
}

struct StatTile: View {
    let title: String; let value: String
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(value).font(.system(size: 13, weight: .bold, design: .rounded)).lineLimit(1).minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(scheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.7)))
    }
}

extension UsageQuery {
    static func monthString(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM"; f.locale = Locale(identifier: "en_US_POSIX"); return f.string(from: d)
    }
    static func monthDate(_ s: String) -> Date? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM"; f.locale = Locale(identifier: "en_US_POSIX"); return f.date(from: s)
    }
}
