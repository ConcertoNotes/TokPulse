import SwiftUI
import AppKit
import TokPulseCore

/// Visual tokens. Accent = warm coral (same family as the logo perch); health colours = the perch's
/// green / amber / coral-red so the product icon itself reads as a health scale.
enum Theme {
    static let panelWidth: CGFloat = 320
    static let corner: CGFloat = 22
    static let cardCorner: CGFloat = 14

    static let coral = Color(.sRGB, red: 0.871, green: 0.463, blue: 0.345)      // #DE7658
    static let coralDeep = Color(.sRGB, red: 0.788, green: 0.373, blue: 0.259)  // #C95F42
    static let coralGradient = LinearGradient(colors: [Color(.sRGB, red: 0.91, green: 0.53, blue: 0.40), coral],
                                              startPoint: .top, endPoint: .bottom)

    static func color(_ h: HealthLevel) -> Color {
        switch h {
        case .ok: return Color(.sRGB, red: 0.31, green: 0.62, blue: 0.43)        // perch green
        case .warning: return Color(.sRGB, red: 0.94, green: 0.66, blue: 0.23)   // perch amber
        case .critical: return Color(.sRGB, red: 0.88, green: 0.33, blue: 0.23)  // perch coral-red
        case .unknown: return Color(.sRGB, red: 0.60, green: 0.62, blue: 0.66)
        }
    }

    static func nsColor(_ h: HealthLevel) -> NSColor { NSColor(color(h)) }

    /// Darker variant for text on tinted banners (readable on light glass).
    static func textColor(_ h: HealthLevel) -> Color {
        switch h {
        case .warning: return Color(.sRGB, red: 0.64, green: 0.40, blue: 0.08)
        case .critical: return Color(.sRGB, red: 0.70, green: 0.20, blue: 0.13)
        case .ok: return Color(.sRGB, red: 0.18, green: 0.45, blue: 0.29)
        case .unknown: return .primary
        }
    }
}

/// White frosted card on top of the glass container (no nested glass).
struct CardBackground: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var tint: Color? = nil
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: Theme.cardCorner, style: .continuous)
                    .fill(tint.map { AnyShapeStyle(LinearGradient(colors: [$0.opacity(scheme == .dark ? 0.22 : 0.20), (scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.55))],
                                                                   startPoint: .topLeading, endPoint: .bottomTrailing)) }
                          ?? AnyShapeStyle(Color.white.opacity(scheme == .dark ? 0.10 : 0.72)))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.cardCorner, style: .continuous)
                    .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.18 : 0.13), lineWidth: 1)
            )
            .shadow(color: .black.opacity(scheme == .dark ? 0.13 : 0.07), radius: 4, y: 2)
    }
}

extension View {
    func card(tint: Color? = nil) -> some View { modifier(CardBackground(tint: tint)) }
}

struct CardDivider: View {
    @Environment(\.displayScale) private var scale

    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.11)).frame(height: 1 / scale)
            .accessibilityHidden(true)
    }
}

struct StatTile: View {
    let title: String
    let value: String
    var valueSize: CGFloat = 13
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(value).font(.system(size: valueSize, weight: .semibold, design: .rounded))
                .lineLimit(1).minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(shape.fill(Color.white.opacity(scheme == .dark ? 0.08 : 0.78)))
        .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
    }
}

enum Fmt {
    static func tokens(_ v: Int64) -> String {
        let d = Double(v)
        if d >= 1_000_000_000 { return String(format: "%.2fB", d / 1_000_000_000) }
        if d >= 1_000_000 { return String(format: "%.1fM", d / 1_000_000) }
        if d >= 1_000 { return String(format: "%.1fK", d / 1_000) }
        return "\(v)"
    }
    static func tokensPrecise(_ v: Int64) -> String {
        let d = Double(v)
        if d >= 1_000_000 { return String(format: "%.2fM", d / 1_000_000) }
        if d >= 1_000 { return String(format: "%.1fK", d / 1_000) }
        return "\(v)"
    }
    static func usd(_ v: Double) -> String { String(format: "$%.2f", v) }
    static func quotaPercent(_ value: Double) -> String {
        if value > 0 && value < 0.1 { return "<0.1%" }
        if value > 99.9 && value < 100 { return ">99.9%" }
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(format: "%.0f%%", rounded) : String(format: "%.1f%%", rounded)
    }
    static func percent(_ v: Double?) -> String {
        guard let v else { return "—" }
        return String(format: "%.1f%%", v * 100)
    }
    static func relative(_ d: Date?, now: Date = Date()) -> String {
        guard let d else { return "从未" }
        let s = now.timeIntervalSince(d)
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        if s < 86400 { return "\(Int(s / 3600)) 小时前" }
        return "\(Int(s / 86400)) 天前"
    }
    static func duration(_ s: TimeInterval) -> String {
        let t = Int(max(60, s))
        let d = t / 86400, h = (t % 86400) / 3600, m = (t % 3600) / 60
        if d > 0 { return "\(d) 天 \(h) 小时" }
        if h > 0 { return "\(h) 小时 \(m) 分" }
        return "\(m) 分钟"
    }
    static func countdown(to d: Date, now: Date = Date()) -> String {
        let s = Int(d.timeIntervalSince(now))
        if s <= 0 { return "已到重置时间" }
        let days = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if days > 0 { return "\(days) 天 \(h) 小时后重置" }
        if h > 0 { return "\(h) 小时 \(m) 分后重置" }
        return "\(max(1, m)) 分钟后重置"
    }
    static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()
    static let dayClock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "M月d日 HH:mm"; return f }()
    static func resetClock(_ d: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(d, inSameDayAs: now) ? clock.string(from: d) : dayClock.string(from: d)
    }
    static func today(_ now: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.month, .day], from: now)
        return "\(c.month ?? 0)月\(c.day ?? 0)日"
    }
    static let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
    /// "2026-11-30" → "11/30 周一"
    static func dayLabel(_ day: String) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: day) else { return day }
        let c = Calendar.current.dateComponents([.month, .day, .weekday], from: d)
        return "\(c.month ?? 0)/\(c.day ?? 0) \(weekdays[(c.weekday ?? 1) - 1])"
    }
    static func monthTitle(_ month: String) -> String {
        let p = month.split(separator: "-")
        return p.count == 2 ? "\(p[0])年\(Int(p[1]) ?? 0)月" : month
    }
    /// Header copy changes with the time of day.
    static func greeting(_ now: Date = Date()) -> (String, String) {
        switch Calendar.current.component(.hour, from: now) {
        case 5..<9: return ("早上好，开工啦", "新的一天，新的灵感")
        case 9..<12: return ("今天也在创造未来", "每一枚 Token 都有价值")
        case 12..<14: return ("午间小憩一下", "补充能量再出发")
        case 14..<18: return ("下午好，保持专注", "每一枚 Token 都有价值")
        case 18..<23: return ("晚上好，辛苦啦", "火力全开！")
        default: return ("夜深啦，早点睡", "火力全开！")
        }
    }
}
