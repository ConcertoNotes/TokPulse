import Charts
import SwiftUI
import TokPulseCore

enum UsageMetric: String, CaseIterable {
    case tokens = "Token", cost = "费用"

    func modelValue(_ model: ModelUsage) -> Double {
        self == .tokens ? Double(model.tokens.total) : model.costUSD
    }

    func axisLabel(_ value: Double) -> String {
        if self == .tokens { return Fmt.tokens(Int64(exactly: value.rounded()) ?? Int64.max) }
        return String(format: value == 0 || value >= 10 ? "$%.0f" : value < 1 ? "$%.2f" : "$%.1f", value)
    }
}

struct UsagePills<Value: Hashable>: View {
    let values: [Value]
    @Binding var selection: Value
    let label: (Value) -> String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(values, id: \.self) { value in
                let selected = selection == value
                Button { selection = value } label: {
                    Text(label(value))
                        .font(.system(size: 11, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(selected ? Color.white.opacity(scheme == .dark ? 0.14 : 0.85) : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
    }
}

struct UsageChartPoint: Identifiable {
    var id: Int { slot }
    let slot: Int
    let label: String
    let bucket: UsageBucket

    var segments: [TokenSegment] {
        var total: Int64 = 0
        return TokenPart.allCases.compactMap { part in
            let value = part.amount(in: bucket.tokens)
            guard value > 0 else { return nil }
            let start = total
            total += value
            return TokenSegment(part: part, start: start, end: total)
        }
    }
}

enum TokenPart: String, CaseIterable, Identifiable {
    case input = "输入", cacheRead = "缓存读取", cacheWrite = "缓存写入", output = "输出"
    var id: Self { self }

    var color: Color {
        switch self {
        case .input: return Color(red: 0.35, green: 0.52, blue: 0.72)
        case .cacheRead: return Theme.color(.ok)
        case .cacheWrite: return Theme.color(.warning)
        case .output: return Theme.coral
        }
    }

    func amount(in tokens: TokenCounts) -> Int64 {
        switch self {
        case .input: return tokens.input
        case .cacheRead: return tokens.cacheRead
        case .cacheWrite: return tokens.cacheWrite
        case .output: return tokens.output
        }
    }
}

struct TokenSegment: Identifiable {
    var id: TokenPart { part }
    let part: TokenPart
    let start: Int64
    let end: Int64
}

struct UsageTrendChart: View {
    let points: [UsageChartPoint]
    let slotCount: Int
    let ticks: [(Int, String)]
    @Binding var metric: UsageMetric
    let totals: TokenCounts
    let hourly: Bool

    @State private var hoveredSlot: Int?

    var body: some View {
        let hovered = hoveredSlot.flatMap { points.indices.contains($0) ? points[$0] : nil }
        let maximum = points.map { metric == .tokens ? Double($0.bucket.tokens.total) : $0.bucket.costUSD }.max() ?? 0
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(hourly ? "每小时趋势" : "每日趋势").font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 6)
                UsagePills(values: UsageMetric.allCases, selection: $metric) { $0.rawValue }.frame(width: 104)
            }
            CardDivider()
            if maximum > 0 {
                chart(hovered: hovered, maximum: maximum)
                    .overlay(alignment: .topLeading) {
                        if let hovered { HStack(spacing: 6) {
                            Text(hovered.label).foregroundStyle(.secondary)
                        Text(metric == .tokens ? "\(hovered.bucket.tokens.total.formatted()) Token" : Fmt.usd(hovered.bucket.costUSD))
                                .fontWeight(.semibold).monospacedDigit()
                        }
                        .font(.system(size: 10))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.regularMaterial, in: Capsule())
                        .allowsHitTesting(false)
                        }
                    }
            } else {
                Text(metric == .tokens ? "这段时间暂无 Token 用量" : "这段时间暂无费用估算")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 94)
            }
            if metric == .tokens {
                CardDivider()
                legend(hovered?.bucket.tokens ?? totals)
            }
        }
        .padding(12)
        .card()
        .onChange(of: metric) { hoveredSlot = nil }
        .onChange(of: points.first?.bucket.start) { hoveredSlot = nil }
    }

    private func chart(hovered: UsageChartPoint?, maximum: Double) -> some View {
        let width = min(14, 175 / Double(max(1, slotCount)))
        return Chart {
            if let hovered {
                RuleMark(x: .value("时段", Double(hovered.slot)))
                    .foregroundStyle(Color.primary.opacity(0.26))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
                    .accessibilityHidden(true)
            }
            ForEach(points) { point in
                if metric == .tokens {
                    ForEach(point.segments) { segment in
                        BarMark(x: .value("时段", Double(point.slot)),
                                yStart: .value("Token", Double(segment.start)),
                                yEnd: .value("Token", Double(segment.end)), width: .fixed(width))
                            .foregroundStyle(segment.part.color)
                            .accessibilityLabel("\(point.label) · \(segment.part.rawValue)")
                            .accessibilityValue("\((segment.end - segment.start).formatted()) Token")
                    }
                } else if point.bucket.costUSD > 0 {
                    BarMark(x: .value("时段", Double(point.slot)), y: .value("费用", point.bucket.costUSD), width: .fixed(width))
                        .foregroundStyle(Theme.coralGradient)
                        .cornerRadius(2)
                        .accessibilityLabel(point.label)
                        .accessibilityValue(Fmt.usd(point.bucket.costUSD))
                }
            }
        }
        .chartXScale(domain: -0.5...(Double(max(1, slotCount)) - 0.5), range: .plotDimension(padding: 15))
        .chartYScale(domain: 0...(maximum * 1.10))
        .chartXAxis {
            AxisMarks(values: ticks.map { Double($0.0) }) { mark in
                AxisTick(length: 3).foregroundStyle(.secondary.opacity(0.3))
                AxisValueLabel(centered: false, anchor: .top, collisionResolution: .disabled) {
                    if let x = mark.as(Double.self), let label = ticks.first(where: { Double($0.0) == x })?.1 {
                        Text(label).font(.system(size: 10)).fixedSize()
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { mark in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3])).foregroundStyle(Color.primary.opacity(0.15))
                AxisValueLabel {
                    if let value = mark.as(Double.self) { Text(metric.axisLabel(value)).font(.system(size: 10)) }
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
        .frame(height: 108)
    }

    private func legend(_ tokens: TokenCounts) -> some View {
        HStack(spacing: 5) {
            ForEach(TokenPart.allCases) { part in
                let amount = part.amount(in: tokens)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 3) {
                        Circle().fill(part.color).frame(width: 6, height: 6).accessibilityHidden(true)
                        Text(part.rawValue).foregroundStyle(.secondary)
                    }
                    Text(Fmt.tokens(amount)).fontWeight(.medium).monospacedDigit()
                }
                .font(.system(size: 10)).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help("\(part.rawValue) · \(amount.formatted()) Token")
            }
        }
    }
}

struct ActivityHeatmap: View {
    let days: [UsageBucket]
    let selectedDay: Date?
    let onSelect: (Date) -> Void

    @State private var hovered: Date?
    private let shades: [Double] = [0.25, 0.46, 0.72, 1]
    private let weekdays = ["一", "", "三", "", "五", "", "日"]

    var body: some View {
        let activeDays = days.filter { $0.tokens.total > 0 }.count
        let peak = days.map(\.tokens.total).max() ?? 0
        let focused = days.first { $0.start == (hovered ?? selectedDay) }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("活动热图").font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text("近 13 周").font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            CardDivider()
            HStack(spacing: 4) {
                VStack(spacing: 3) {
                    ForEach(weekdays.indices, id: \.self) { index in
                        Text(weekdays[index]).font(.system(size: 9)).foregroundStyle(.secondary)
                            .frame(width: 10, height: 12)
                    }
                }
                .accessibilityHidden(true)
                ForEach(0..<13) { week in
                    VStack(spacing: 3) {
                        ForEach(0..<7) { row in
                            let index = week * 7 + row
                            if index < days.count {
                                cell(days[index], peak: peak)
                            } else {
                                Color.clear.frame(maxWidth: .infinity).frame(height: 12).accessibilityHidden(true)
                            }
                        }
                    }
                }
            }
            HStack(spacing: 4) {
                Text(focused.map { "\(Fmt.dayLabel($0.key)) · \(Fmt.tokens($0.tokens.total)) Token" }
                     ?? (activeDays > 0 ? "\(activeDays) 个活跃日" : "暂无活动"))
                    .lineLimit(1)
                Spacer(minLength: 2)
                Text("少")
                ForEach(shades, id: \.self) { shade in
                    RoundedRectangle(cornerRadius: 2).fill(Theme.coral.opacity(shade)).frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                }
                Text("多")
            }
            .font(.system(size: 10)).foregroundStyle(.secondary)
            .frame(height: 14)
        }
        .padding(12)
        .card()
    }

    private func cell(_ day: UsageBucket, peak: Int64) -> some View {
        let count = day.tokens.total
        let strength = sqrt(Double(count) / Double(max(1, peak)))
        let fill = count > 0 ? Theme.coral.opacity(shades[min(shades.count - 1, Int(strength * Double(shades.count)))]) : Color.primary.opacity(0.09)
        let outline = day.start == selectedDay || day.start == hovered
        let label = "\(day.key) · \(count.formatted()) Token"
        return Button { onSelect(day.start) } label: {
            RoundedRectangle(cornerRadius: 2.5).fill(fill)
                .overlay {
                    if outline { RoundedRectangle(cornerRadius: 2.5).strokeBorder(Color.primary.opacity(0.65), lineWidth: 1) }
                }
                .frame(maxWidth: .infinity).frame(height: 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = day.start }
            else if hovered == day.start { hovered = nil }
        }
        .help("\(label) · 查看每小时用量")
        .accessibilityLabel("查看 \(day.key) 的用量")
        .accessibilityValue("\(count.formatted()) Token")
        .accessibilityAddTraits(day.start == selectedDay ? .isSelected : [])
    }
}

struct UsageModelsCard: View {
    let models: [ModelUsage]
    let metric: UsageMetric
    let unpriced: [String]
    @Binding var expanded: Bool

    var body: some View {
        let ranked = models.sorted { lhs, rhs in
            let left = metric.modelValue(lhs), right = metric.modelValue(rhs)
            return left == right ? lhs.model < rhs.model : left > right
        }
        let total = ranked.reduce(0) { $0 + metric.modelValue($1) }
        VStack(alignment: .leading, spacing: 8) {
            Text("模型排行").font(.system(size: 12.5, weight: .semibold))
            CardDivider()
            ForEach(expanded ? ranked : Array(ranked.prefix(3))) { model in
                let share = total > 0 ? metric.modelValue(model) / total : 0
                let value = metric == .tokens ? Fmt.tokens(model.tokens.total)
                    : unpriced.contains(model.model) && model.costUSD == 0 ? "—" : Fmt.usd(model.costUSD)
                HStack(spacing: 8) {
                    Text(model.model).lineLimit(1).frame(width: 100, alignment: .leading)
                        .help(model.model)
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            Capsule().fill(Theme.coral.opacity(0.85)).frame(width: proxy.size.width * share)
                        }
                    }
                    .frame(height: 4).accessibilityHidden(true)
                    Text(value).foregroundStyle(.secondary).monospacedDigit()
                        .frame(width: 56, alignment: .trailing)
                        .help(Fmt.percent(total > 0 ? share : nil))
                }
                .font(.system(size: 11))
                .accessibilityElement(children: .combine)
            }
            if ranked.count > 3 {
                UsageExpandButton(expanded: $expanded, title: "展开全部 \(ranked.count) 个模型")
            }
        }
        .padding(12)
        .card()
    }
}

struct UsageExpandButton: View {
    @Binding var expanded: Bool
    let title: String

    var body: some View {
        Button { expanded.toggle() } label: {
            HStack(spacing: 4) {
                Text(expanded ? "收起" : title)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
            }
            .font(.system(size: 10.5, weight: .medium))
            .frame(maxWidth: .infinity).padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
