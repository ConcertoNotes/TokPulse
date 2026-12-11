import AppKit
import SwiftUI
import TokPulseCore
import UniformTypeIdentifiers

enum BillingRange: String, CaseIterable, Identifiable {
    case today = "今日", week = "7 天", month30 = "30 天", calendarMonth = "按月", custom = "自定义"
    var id: String { rawValue }
}

struct BillingView: View {
    let engine: MonitorEngine
    let family: ProviderFamily?
    let scrollToTop: () -> Void

    @State private var range = BillingRange(rawValue: ProcessInfo.processInfo.environment["TOKPULSE_RANGE"] ?? "") ?? .week
    @State private var metric = UsageMetric.tokens
    @State private var month = UsageQuery.monthString(.now)
    @State private var customFrom = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: .now))!
    @State private var customTo = Calendar.current.startOfDay(for: .now)
    @State private var report: RangeReport?
    @State private var reportFilter: Filter?
    @State private var reportFailed = false
    @State private var reportRequest: UUID?
    @State private var activity: [UsageBucket] = []
    @State private var activityFamily: ProviderFamily?
    @State private var activityRequest: UUID?
    @State private var detailsExpanded = false
    @State private var modelsExpanded = false

    private struct Filter: Equatable {
        let family: ProviderFamily?
        let range: BillingRange
        let month: String?
        let customFrom: Date?
        let customTo: Date?
    }

    private var filter: Filter {
        Filter(family: family, range: range, month: range == .calendarMonth ? month : nil,
               customFrom: range == .custom ? customFrom : nil, customTo: range == .custom ? customTo : nil)
    }

    var body: some View {
        VStack(spacing: 9) {
            if family == .cursor { cursorImport }
            UsagePills(values: BillingRange.allCases, selection: $range) { $0.rawValue }
            if range == .calendarMonth { monthPicker }
            if range == .custom { customPicker }
            if reportFilter == filter, let report {
                summary(report)
                UsageTrendChart(points: chartPoints(report), slotCount: range == .calendarMonth ? daysInMonth : report.buckets.count,
                                ticks: axisLabels(report), metric: $metric, totals: report.tokens,
                                hourly: report.granularity == .hour)
                if activityFamily == family, !activity.isEmpty {
                    ActivityHeatmap(days: activity, selectedDay: range == .custom && customFrom == customTo ? customFrom : nil,
                                    onSelect: selectDay)
                }
                if !report.byModel.isEmpty {
                    UsageModelsCard(models: report.byModel, metric: metric, unpriced: report.unpricedModels, expanded: $modelsExpanded)
                }
                detailList(report)
                if range == .calendarMonth { monthHistory(report.recentMonths) }
            } else if reportFilter == filter && reportFailed {
                Text("暂时无法读取本机用量").font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80).card()
            } else {
                LoadingCard()
            }
        }
        .onChange(of: filter, initial: true) {
            detailsExpanded = false
            modelsExpanded = false
            loadReport()
        }
        .onChange(of: family, initial: true) { loadActivity() }
        .onChange(of: engine.lastRefreshAt) { loadReport(); loadActivity() }
        .onDisappear { reportRequest = nil; activityRequest = nil }
    }

    private var cursorImport: some View {
        HStack(spacing: 8) {
            Text(engine.cursorImportMessage ?? "导入 Cursor 用量页导出的 CSV")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Button("导入 CSV") {
                let panel = NSOpenPanel()
                panel.title = "导入 Cursor 用量"
                panel.allowedContentTypes = [.commaSeparatedText]
                NSApp.activate(ignoringOtherApps: true)
                panel.begin { response in
                    if response == .OK, let url = panel.url { engine.importCursor(from: url) }
                }
            }
            .controlSize(.small)
        }
        .padding(10)
        .card()
    }

    private var title: String {
        switch range {
        case .today: return "今日"
        case .week: return "近 7 天"
        case .month30: return "近 30 天"
        case .calendarMonth: return Fmt.monthTitle(month)
        case .custom:
            let from = Self.shortDay.string(from: customFrom)
            return customFrom == customTo ? from : "\(from) – \(Self.shortDay.string(from: customTo))"
        }
    }

    private func summary(_ report: RangeReport) -> some View {
        let tokens = report.tokens
        let hasEstimate = report.unpricedModels.count < report.byModel.count || report.unpricedModels.isEmpty
        let cost = hasEstimate ? Fmt.usd(report.totalCostUSD) : "—"
        let hourly = report.granularity == .hour
        let count = max(1, report.activeBuckets)
        let peak = report.buckets.map(\.tokens.total).max() ?? 0
        let tiles = metric == .tokens
            ? [("活跃\(hourly ? "小时" : "天数")", "\(report.activeBuckets) \(hourly ? "小时" : "天")"),
               (hourly ? "活跃时均" : "活跃日均", Fmt.tokens(tokens.total / Int64(count))),
               (hourly ? "最高时段" : "最高一天", peak > 0 ? Fmt.tokens(peak) : "—")]
            : [("活跃\(hourly ? "小时" : "天数")", "\(report.activeBuckets) \(hourly ? "小时" : "天")"),
               (hourly ? "活跃时均" : "活跃日均", hasEstimate ? Fmt.usd(report.averagePerActiveUSD) : "—"),
               (hourly ? "最高时段" : "最高一天", report.peak.map { Fmt.usd($0.costUSD) } ?? "—")]
        return VStack(spacing: 6) {
            UsagePulseCapsule(
                title: "\(title) · \(metric == .tokens ? "Token" : "API 等值费用")",
                value: metric == .tokens ? Fmt.tokens(tokens.total) : cost,
                subtitle: metric == .tokens ? "\(tokens.requests) 条用量记录" : "按 API 标价折算",
                secondary: metric == .tokens ? "估算费用 \(cost)" : "\(Fmt.tokens(tokens.total)) Token",
                tokenTotal: tokens.total
            )
            HStack(spacing: 6) {
                ForEach(tiles.indices, id: \.self) { StatTile(title: tiles[$0].0, value: tiles[$0].1) }
            }
            if !report.unpricedModels.isEmpty {
                Text("\(report.unpricedModels.count) 个模型缺少标价，未计入费用")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(report.unpricedModels.joined(separator: "、"))
            }
        }
    }

    private var monthPicker: some View {
        HStack {
            Button { shiftMonth(-1) } label: { Image(systemName: "chevron.left").padding(5) }
                .accessibilityLabel("上个月")
            Spacer(minLength: 0)
            Text(Fmt.monthTitle(month)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button { shiftMonth(1) } label: { Image(systemName: "chevron.right").padding(5) }
                .accessibilityLabel("下个月")
                .disabled(month >= UsageQuery.monthString(.now))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
    }

    private var customPicker: some View {
        let cal = Calendar.current
        let earliest = cal.date(byAdding: .day, value: -365, to: customTo)!
        let latest = min(Date(), cal.date(byAdding: .day, value: 366, to: customFrom)!.addingTimeInterval(-1))
        return HStack(spacing: 6) {
            DatePicker("起始日期", selection: $customFrom, in: earliest...customTo, displayedComponents: .date).labelsHidden()
            Text("至").font(.system(size: 11)).foregroundStyle(.secondary)
            DatePicker("结束日期", selection: $customTo, in: customFrom...latest, displayedComponents: .date).labelsHidden()
            Spacer(minLength: 0)
        }
        .datePickerStyle(.field).controlSize(.small)
        .padding(10).card()
    }

    private func chartPoints(_ report: RangeReport) -> [UsageChartPoint] {
        report.buckets.enumerated().map { index, bucket in
            let label = report.granularity == .hour ? Self.dayHour.string(from: bucket.start) : Fmt.dayLabel(bucket.key)
            return UsageChartPoint(slot: index, label: label, bucket: bucket)
        }
    }

    private var daysInMonth: Int {
        guard let first = UsageQuery.monthDate(month) else { return 31 }
        return Calendar.current.range(of: .day, in: .month, for: first)?.count ?? 31
    }

    private func axisLabels(_ report: RangeReport) -> [(Int, String)] {
        if range == .calendarMonth {
            return [1, 8, 15, 22, daysInMonth].map { ($0 - 1, "\($0)日") }
        }
        guard !report.buckets.isEmpty else { return [] }
        let last = report.buckets.count - 1
        let fmt = report.granularity == .hour ? Self.hourTick : Self.shortDay
        return Set([0, last / 3, last * 2 / 3, last]).sorted().map { ($0, fmt.string(from: report.buckets[$0].start)) }
    }

    private func detailList(_ report: RangeReport) -> some View {
        let hourly = report.granularity == .hour
        let active = report.buckets.filter { $0.tokens.total > 0 }.reversed()
        return VStack(alignment: .leading, spacing: 6) {
            Text(hourly ? "时段明细" : "每日明细").font(.system(size: 12.5, weight: .semibold))
            CardDivider()
            if active.isEmpty { Text("这段时间暂无用量").font(.system(size: 11.5)).foregroundStyle(.secondary) }
            ForEach(detailsExpanded ? Array(active) : Array(active.prefix(4))) { bucket in
                let label = hourly ? Self.dayHour.string(from: bucket.start) : Fmt.dayLabel(bucket.key)
                historyRow(label, tokens: bucket.tokens.total, cost: bucket.costUSD)
            }
            if active.count > 4 {
                UsageExpandButton(expanded: $detailsExpanded, title: "展开全部 \(active.count) 项")
            }
        }
        .padding(12).card()
    }

    private func monthHistory(_ months: [MonthSummary]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("每月汇总").font(.system(size: 12.5, weight: .semibold))
            CardDivider()
            if months.isEmpty { Text("暂无历史").font(.system(size: 11.5)).foregroundStyle(.secondary) }
            ForEach(months.prefix(3)) { item in
                Button { month = item.month } label: {
                    historyRow(Fmt.monthTitle(item.month), tokens: item.tokens, cost: item.costUSD)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item.month == month ? .isSelected : [])
            }
        }
        .padding(12).card()
    }

    private func historyRow(_ label: String, tokens: Int64, cost: Double) -> some View {
        HStack {
            Text(label).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
            Spacer(minLength: 6)
            Text(Fmt.tokens(tokens)).foregroundStyle(.secondary)
            Text(Fmt.usd(cost)).foregroundStyle(Theme.coralDeep)
                .frame(minWidth: 58, alignment: .trailing)
        }
        .font(.system(size: 11, design: .rounded)).monospacedDigit()
        .padding(.vertical, 4)
    }

    private func selectDay(_ day: Date) {
        customFrom = day
        customTo = day
        range = .custom
        scrollToTop()
    }

    private func shiftMonth(_ by: Int) {
        guard let date = UsageQuery.monthDate(month), let next = Calendar.current.date(byAdding: .month, value: by, to: date) else { return }
        month = UsageQuery.monthString(next)
    }

    private func loadReport() {
        let cal = Calendar.current
        let now = Date()
        let today = cal.startOfDay(for: now)
        var from: Date
        var end = now
        var granularity = UsageGranularity.day
        switch range {
        case .today:
            from = today
            granularity = .hour
        case .week:
            from = cal.date(byAdding: .day, value: -6, to: today)!
        case .month30:
            from = cal.date(byAdding: .day, value: -29, to: today)!
        case .calendarMonth:
            from = UsageQuery.monthDate(month) ?? today
            end = min(now, cal.date(byAdding: .month, value: 1, to: from)!)
        case .custom:
            from = cal.startOfDay(for: customFrom)
            let last = cal.startOfDay(for: customTo)
            end = min(now, cal.date(byAdding: .day, value: 1, to: last)!)
            if (cal.dateComponents([.day], from: from, to: last).day ?? 0) <= 1 { granularity = .hour }
        }
        let currentFilter = filter
        if reportFilter != currentFilter {
            report = nil
            reportFailed = false
        }
        reportFilter = currentFilter
        let id = UUID()
        reportRequest = id
        engine.range(family: family, from: from, to: end, granularity: granularity, includeMonthSummaries: range == .calendarMonth) { result in
            guard reportRequest == id else { return }
            report = result
            reportFailed = result == nil
        }
    }

    private func loadActivity() {
        let id = UUID()
        let selectedFamily = family
        activityRequest = id
        engine.recentActivity(family: family) { result in
            guard activityRequest == id else { return }
            activityFamily = selectedFamily
            activity = result
        }
    }

    private static func dateFormat(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.dateFormat = format
        return f
    }
    private static let shortDay = dateFormat("M/d")
    private static let dayHour = dateFormat("M/d HH:mm")
    private static let hourTick = dateFormat("H时")
}

extension UsageQuery {
    static func monthString(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM"; f.locale = Locale(identifier: "en_US_POSIX"); return f.string(from: d)
    }
    static func monthDate(_ s: String) -> Date? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM"; f.locale = Locale(identifier: "en_US_POSIX"); return f.date(from: s)
    }
}
