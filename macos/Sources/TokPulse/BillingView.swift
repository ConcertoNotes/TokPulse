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
    @State private var loadedBilling: MonthBilling?
    @State private var history: [MonthSummary] = []
    @State private var expanded = false

    private var isCurrentMonth: Bool { month >= UsageQuery.monthString(Date()) }
    private var data: MonthBilling? {
        guard let loadedBilling, loadedBilling.month == month, loadedBilling.family == family else { return nil }
        return loadedBilling
    }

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
            CostChart(title: "每日花费", points: chartPoints, slotCount: daysInMonth,
                      xLabels: [1, 8, 15, 22, daysInMonth].map { ($0 - 1, "\($0)日") })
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
            CardDivider()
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
    private var chartPoints: [CostChartPoint] {
        (data?.days ?? []).compactMap { day in
            guard let number = Int(day.day.suffix(2)), (1...daysInMonth).contains(number) else { return nil }
            return CostChartPoint(slot: number - 1, label: Fmt.dayLabel(day.day), cost: day.costUSD)
        }
    }
    private func shift(_ by: Int) {
        guard let d = UsageQuery.monthDate(month), let n = Calendar.current.date(byAdding: .month, value: by, to: d) else { return }
        month = UsageQuery.monthString(n); expanded = false; load()
    }
    private func load() { engine.billing(family: family, month: month) { r in loadedBilling = r?.0; history = r?.1 ?? [] } }
}

// MARK: - Today (hourly) / 7 days / 30 days / custom

struct RangeBillingSection: View {
    let engine: MonitorEngine
    let family: ProviderFamily
    let range: BillingRange
    @State private var report: RangeReport?
    @State private var requestID: UUID?
    @State private var expanded = false
    @State private var customFrom = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: Date()))!
    @State private var customTo = Date()

    var body: some View {
        VStack(spacing: 9) {
            if range == .custom { customPicker }
            HeroCard(title: { Text("\(title) · 花费") }, amount: report?.totalCostUSD ?? 0, tiles: tiles,
                     caption: "按 API 标价折算 · \(Fmt.tokens(report?.tokens.total ?? 0)) tokens · \(report?.tokens.requests ?? 0) 次请求")
            CostChart(title: hourly ? "每小时花费" : "每日花费", points: chartPoints,
                      slotCount: report?.buckets.count ?? 0, xLabels: xLabels)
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

    private var chartPoints: [CostChartPoint] {
        (report?.buckets ?? []).enumerated().map { index, bucket in
            let label = hourly ? "\(Fmt.dayLabel(String(bucket.key.prefix(10)))) \(hourLabel(bucket.start))" : Fmt.dayLabel(bucket.key)
            return CostChartPoint(slot: index, label: label, cost: bucket.costUSD)
        }
    }
    private var xLabels: [(Int, String)] {
        guard let b = report?.buckets, !b.isEmpty else { return [] }
        let f = DateFormatter(); f.dateFormat = hourly ? "H时" : "M/d"
        let last = b.count - 1
        let indices = [0, last / 3, last * 2 / 3, last]
        return Array(Set(indices)).sorted().map { ($0, f.string(from: b[$0].start)) }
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
            CardDivider()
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
        let id = UUID()
        requestID = id
        report = nil
        engine.range(family: family, from: from, to: to, granularity: g) { result in
            if requestID == id { report = result }
        }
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

struct CostChartPoint: Identifiable {
    let slot: Int
    let label: String
    let cost: Double
    var id: Int { slot }
}

struct CostChart: View {
    let title: String
    let points: [CostChartPoint]
    let slotCount: Int
    let xLabels: [(Int, String)]
    @State private var hoveredSlot: Int?

    var body: some View {
        let hovered = points.first { $0.slot == hoveredSlot }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 0)
                if let hovered {
                    HStack(spacing: 6) {
                        Text(hovered.label).foregroundStyle(.secondary)
                        Text(Fmt.usd(hovered.cost)).fontWeight(.semibold).monospacedDigit()
                    }
                    .font(.system(size: 10.5))
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.primary.opacity(0.06), in: Capsule())
                }
            }
            .frame(height: 22)
            CardDivider()
            Chart {
                if let hovered {
                    RuleMark(x: .value("日期", Double(hovered.slot)))
                        .foregroundStyle(Theme.coral.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
                        .accessibilityHidden(true)
                }
                ForEach(points) { point in
                    BarMark(x: .value("日期", Double(point.slot)), y: .value("费用", point.cost),
                            width: .fixed(min(5, 232 / Double(max(1, slotCount)))))
                        .foregroundStyle(LinearGradient(colors: [Theme.coral.opacity(hoveredSlot == point.slot ? 1 : 0.85), Theme.coral.opacity(0.45)],
                                                        startPoint: .top, endPoint: .bottom))
                        .cornerRadius(2)
                        .accessibilityLabel(point.label)
                        .accessibilityValue(Fmt.usd(point.cost))
                }
            }
            .chartXScale(domain: -0.5...(Double(max(1, slotCount)) - 0.5), range: .plotDimension(padding: 15))
            .chartXAxis {
                AxisMarks(values: xLabels.map { Double($0.0) }) { mark in
                    AxisTick(length: 3).foregroundStyle(.secondary.opacity(0.3))
                    AxisValueLabel(centered: false, anchor: .top, collisionResolution: .disabled) {
                        if let x = mark.as(Double.self), let label = xLabels.first(where: { Double($0.0) == x })?.1 {
                            Text(label).font(.system(size: 10))
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3])).foregroundStyle(Color.primary.opacity(0.12))
                    AxisValueLabel {
                        if let d = v.as(Double.self) {
                            Text(String(format: d == 0 || d >= 10 ? "$%.0f" : d < 1 ? "$%.2f" : "$%.1f", d)).font(.system(size: 10))
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            guard case .active(let location) = phase,
                                  let plot = proxy.plotFrame.map({ geometry[$0] }), plot.contains(location),
                                  let x: Double = proxy.value(atX: location.x - plot.minX) else {
                                hoveredSlot = nil
                                return
                            }
                            hoveredSlot = Int(exactly: x.rounded())
                        }
                }
            }
            .frame(height: 92)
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
            CardDivider()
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

extension UsageQuery {
    static func monthString(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM"; f.locale = Locale(identifier: "en_US_POSIX"); return f.string(from: d)
    }
    static func monthDate(_ s: String) -> Date? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM"; f.locale = Locale(identifier: "en_US_POSIX"); return f.date(from: s)
    }
}
