import SwiftUI
import TokPulseCore

enum PanelTab: String, CaseIterable { case overview = "概览", billing = "账单 $" }

struct PanelRootView: View {
    let engine: MonitorEngine
    var onSizeChange: (CGSize) -> Void
    var openSettings: () -> Void
    /// Tallest the panel may be on this screen; the middle section scrolls beyond that.
    var maxHeight: CGFloat = 900
    @State private var contentHeight: CGFloat = 0
    @State private var tab: PanelTab = ProcessInfo.processInfo.environment["TOKPULSE_TAB"] == "billing" ? .billing : .overview

    private var family: ProviderFamily { engine.settings.selectedFamily }

    var body: some View {
        VStack(spacing: 9) {
            HeaderView(engine: engine)
            FamilySwitcher(selection: Binding(get: { engine.settings.selectedFamily },
                                              set: { engine.settings.selectedFamily = $0 }))
            HStack {
                TabPills(selection: $tab)
                Spacer()
                Text(rightLabel).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ScrollView(.vertical, showsIndicators: false) {
                Group {
                    if let snap = engine.snapshot {
                        switch tab {
                        case .overview: OverviewView(engine: engine, family: snap.family(family))
                        case .billing: BillingView(engine: engine, family: family)
                        }
                    } else {
                        LoadingCard()
                    }
                }
                .transition(.opacity)
                .background(GeometryReader { g in Color.clear.preference(key: ContentHeightKey.self, value: g.size.height) })
            }
            .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
            // Natural height when it fits; otherwise cap and scroll (header, switchers and footer stay put).
            .frame(height: max(80, min(contentHeight, maxHeight - 170)))
            FooterView(engine: engine, openSettings: openSettings)
        }
        .padding(12)
        .frame(width: Theme.panelWidth)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.snappy(duration: 0.22), value: tab)
        .animation(.snappy(duration: 0.22), value: family)
    }

    /// Overview: which mode this family is in. Billing: today's date.
    private var rightLabel: String {
        guard tab == .overview, let f = engine.snapshot?.family(family) else { return Fmt.today() }
        if f.auth.contains(where: { $0.mode == .mixedMode }) { return "混合模式" }
        if f.apiMode != nil && f.accounts.isEmpty { return "API 模式" }
        if f.apiMode != nil && !f.accounts.isEmpty { return "订阅 + API" }
        if !f.accounts.isEmpty || f.auth.contains(where: { $0.mode == .expired }) { return "订阅模式" }
        return f.apiMode != nil ? "API 模式" : "未连接"
    }
}

struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: header

struct HeaderView: View {
    let engine: MonitorEngine

    var body: some View {
        let (title, subtitle) = Fmt.greeting()
        HStack(spacing: 10) {
            LogoTile(size: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { engine.manualRefresh() } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(engine.isRefreshing ? 360 : 0))
                    .animation(engine.isRefreshing ? .linear(duration: 0.9).repeatForever(autoreverses: false) : .default, value: engine.isRefreshing)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("刷新（30 秒内重复点击只重新读取缓存）")
        }
    }
}

// MARK: switchers

struct FamilySwitcher: View {
    @Binding var selection: ProviderFamily
    @Namespace private var ns
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 0) {
            ForEach(ProviderFamily.allCases, id: \.self) { f in
                Button { selection = f } label: {
                    HStack(spacing: 5) {
                        ToolIcon(family: f, size: 15)
                        Text(f == .claude ? "Claude" : "Codex")
                    }
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(selection == f ? Color.white : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background {
                            if selection == f {
                                Capsule().fill(Theme.coralGradient)
                                    .shadow(color: Theme.coral.opacity(0.35), radius: 6, y: 2)
                                    .matchedGeometryEffect(id: "cap", in: ns)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(3)
        .background(Capsule().fill(scheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.55)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(scheme == .dark ? 0.12 : 0.8), lineWidth: 0.8))
    }
}

struct TabPills: View {
    @Binding var selection: PanelTab
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 6) {
            ForEach(PanelTab.allCases, id: \.self) { t in
                Button { selection = t } label: {
                    Text(t.rawValue)
                        .font(.system(size: 11.5, weight: selection == t ? .semibold : .regular))
                        .foregroundStyle(selection == t ? Color.white : Color.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 3.5)
                        .background {
                            if selection == t {
                                Capsule().fill(Theme.coral).matchedGeometryEffect(id: "pill", in: ns)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
    }
}

// MARK: footer

struct FooterView: View {
    let engine: MonitorEngine
    var openSettings: () -> Void

    var body: some View {
        let (level, text) = dataHealth
        HStack(spacing: 6) {
            Circle().fill(Theme.color(level)).frame(width: 6, height: 6)
            Text(text).font(.system(size: 10.5)).foregroundStyle(.secondary)
            Spacer()
            Button(action: openSettings) {
                Image(systemName: "gearshape").font(.system(size: 12.5))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .foregroundStyle(.secondary)
            .help("设置")
        }
        .padding(.horizontal, 2)
    }

    private var dataHealth: (HealthLevel, String) {
        guard let s = engine.snapshot else { return (.unknown, "等待数据") }
        if engine.lastError != nil { return (.critical, "本地数据库异常") }
        if (s.claude.dataNotes + s.codex.dataNotes).contains(where: { $0.contains("索引") }) { return (.warning, "正在建立本地索引") }
        let accounts = s.claude.accounts + s.codex.accounts
        let expired = (s.claude.auth + s.codex.auth).contains { $0.mode == .expired }
        if expired || (!accounts.isEmpty && s.health == .unknown) { return (.warning, "额度数据待更新") }
        let age = Date().timeIntervalSince(engine.lastRefreshAt ?? s.generatedAt)
        if age > 900 { return (.warning, "数据可能已过期 · \(Fmt.relative(engine.lastRefreshAt ?? s.generatedAt))更新") }
        // TOKPULSE itself is current, but a quota source may lag (e.g. Claude Desktop's local record).
        if let oldest = accounts.flatMap(\.windows).filter({ $0.isStale() }).map(\.observedAt).min() {
            return (.warning, "额度为 \(Fmt.relative(oldest))的读数 · 非实时")
        }
        return (.ok, "已连接本地数据源 · 实时更新")
    }
}

struct LoadingCard: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在读取本地数据…").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 80)
        .card()
    }
}
