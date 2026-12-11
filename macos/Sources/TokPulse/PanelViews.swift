import SwiftUI
import TokPulseCore

enum PanelTab: String, CaseIterable { case quota = "额度", billing = "用量" }

struct PanelRootView: View {
    let engine: MonitorEngine
    var onSizeChange: (CGSize) -> Void
    var openSettings: () -> Void
    /// Tallest the panel may be on this screen; the middle section scrolls beyond that.
    var maxHeight: CGFloat = 900
    @State private var contentHeight: CGFloat = 0
    @State private var tab: PanelTab = ProcessInfo.processInfo.environment["TOKPULSE_TAB"] == "billing" ? .billing : .quota
    @State private var allUsageSources = ProcessInfo.processInfo.environment["TOKPULSE_TAB"] == "billing"
    @State private var choosingSource = false

    private var family: ProviderFamily { engine.settings.selectedFamily }
    private var source: ProviderFamily? { tab == .billing && allUsageSources ? nil : family }
    private var liveQuotaSource: ProviderFamily? {
        guard tab == .quota else { return nil }
        return family.hasStandaloneQuota || (family == .codex && engine.settings.codexLiveQuery) ? family : nil
    }

    var body: some View {
        VStack(spacing: 9) {
            HeaderView(engine: engine, checkingQuota: liveQuotaSource.map(engine.checkingClientQuotas.contains) ?? false) {
                if let liveQuotaSource { engine.refreshClientQuota(liveQuotaSource) }
                else { engine.manualRefresh() }
            }
            SourcePicker(selection: source, expanded: $choosingSource)
            HStack {
                TabPills(selection: $tab)
                Spacer()
                Text(rightLabel).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            CardDivider()
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 9) {
                        if choosingSource {
                            SourceList(selection: source, showsAll: tab == .billing) { choice in
                                if let choice {
                                    engine.settings.selectedFamily = choice
                                    allUsageSources = false
                                } else {
                                    allUsageSources = true
                                }
                                choosingSource = false
                            }
                        }
                        Group {
                            if tab == .quota {
                                if family == .claude || family == .codex {
                                    if let snap = engine.snapshot {
                                        OverviewView(engine: engine, family: snap.family(family))
                                    } else {
                                        LoadingCard()
                                    }
                                } else {
                                    ClientQuotaCard(engine: engine, family: family)
                                }
                            } else if engine.snapshot != nil {
                                BillingView(engine: engine, family: source) { proxy.scrollTo("panel-top", anchor: .top) }
                            } else {
                                LoadingCard()
                            }
                        }
                    }
                    .id("panel-top")
                    .background(GeometryReader { g in Color.clear.preference(key: ContentHeightKey.self, value: g.size.height) })
                }
                .onChange(of: tab) {
                    choosingSource = false
                    proxy.scrollTo("panel-top", anchor: .top)
                }
                .onChange(of: source) { proxy.scrollTo("panel-top", anchor: .top) }
                .onChange(of: choosingSource) { if choosingSource { proxy.scrollTo("panel-top", anchor: .top) } }
            }
            .onPreferenceChange(ContentHeightKey.self) { contentHeight = $0 }
            .frame(height: max(80, min(contentHeight, maxHeight - 170)))
            FooterView(engine: engine, openSettings: openSettings, usage: tab == .billing, family: family)
        }
        .padding(12)
        .frame(width: Theme.panelWidth)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.snappy(duration: 0.22), value: tab)
    }

    private var rightLabel: String {
        if tab == .billing { return Fmt.today() }
        if family != .claude && family != .codex {
            return engine.clientQuotas[family]?.plan ?? ""
        }
        guard let f = engine.snapshot?.family(family) else { return "" }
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
    let checkingQuota: Bool
    let onRefresh: () -> Void

    var body: some View {
        let (title, subtitle) = Fmt.greeting()
        let refreshing = checkingQuota || engine.isRefreshing
        HStack(spacing: 10) {
            LogoTile(size: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(action: onRefresh) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(refreshing ? 360 : 0))
                    .animation(refreshing ? .linear(duration: 0.9).repeatForever(autoreverses: false) : .default, value: refreshing)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityLabel("刷新")
            .help("刷新当前页面（30 秒内重复点击使用缓存）")
        }
    }
}

// MARK: switchers

private struct SourcePicker: View {
    let selection: ProviderFamily?
    @Binding var expanded: Bool

    var body: some View {
        Button { expanded.toggle() } label: {
            HStack(spacing: 7) {
                if let selection {
                    ToolIcon(family: selection, size: 16)
                } else {
                    Image(systemName: "square.stack").foregroundStyle(Theme.coralDeep).frame(width: 16, height: 16)
                }
                Text(selection?.usageName ?? "全部来源 · 合计").lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(Color.primary.opacity(0.065), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("数据来源")
        .accessibilityValue(selection?.usageName ?? "全部来源")
    }
}

private struct SourceList: View {
    let selection: ProviderFamily?
    let showsAll: Bool
    let onSelect: (ProviderFamily?) -> Void

    var body: some View {
        VStack(spacing: 1) {
            ForEach((showsAll ? [nil] : []) + ProviderFamily.panelSources.map(Optional.some), id: \.self) { source in
                let selected = source == selection
                Button { onSelect(source) } label: {
                    HStack {
                        if let source {
                            ToolIcon(family: source, size: 16)
                        } else {
                            Image(systemName: "square.stack").foregroundStyle(Theme.coralDeep).frame(width: 16, height: 16)
                        }
                        Text(source?.usageName ?? "全部来源 · 合计")
                        Spacer(minLength: 0)
                        if selected { Image(systemName: "checkmark").foregroundStyle(Theme.coralDeep) }
                    }
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .padding(.horizontal, 10)
                    .frame(height: 27)
                    .background(Color.primary.opacity(selected ? 0.065 : 0), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(5)
        .card()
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
                .accessibilityAddTraits(selection == t ? .isSelected : [])
            }
        }
    }
}

// MARK: footer

struct FooterView: View {
    let engine: MonitorEngine
    var openSettings: () -> Void
    var usage = false
    let family: ProviderFamily

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let (level, text) = dataHealth(now: context.date)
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
    }

    private func dataHealth(now: Date) -> (HealthLevel, String) {
        if !usage && family != .claude && family != .codex {
            if engine.checkingClientQuotas.contains(family) { return (.unknown, "正在读取额度") }
            if !engine.isOnline && family.hasStandaloneQuota { return (.warning, "离线 · 暂停额度查询") }
            guard let reading = engine.clientQuotas[family], reading.hasReading else {
                return (.unknown, "额度 · \(family.usageName)")
            }
            switch reading.readStatus(now: now) {
            case .none: return (.unknown, "额度 · \(family.usageName)")
            case .waiting: return (.warning, "额度已到重置时间")
            case .stale(let at): return (.warning, "额度 · \(Fmt.relative(at, now: now))读数")
            case .current(let at): return (.ok, "额度 · \(Fmt.relative(at, now: now))更新")
            }
        }
        guard let s = engine.snapshot else { return (.unknown, "等待数据") }
        if engine.lastError != nil { return (.critical, "本地数据库异常") }
        if usage {
            if s.indexingUsageSources == true || s.claude.dataNotes.contains(where: { $0.contains("索引") }) {
                return (.warning, "正在建立本地用量索引")
            }
            return (.ok, "用量 · 来自本地记录")
        }
        let family = s.family(self.family)
        if family.dataNotes.contains(where: { $0.contains("索引") }) { return (.warning, "正在建立本地索引") }
        let selectedID = engine.settings.selectedClaudeAccountId
        let account = family.selectedAccount(id: selectedID)
        let source = account?.clients.first?.shortName ?? "额度"
        if self.family == .codex && engine.settings.codexLiveQuery {
            if engine.checkingClientQuotas.contains(.codex) { return (.unknown, "正在读取 Codex 额度") }
            if !engine.isOnline { return (.warning, "离线 · 暂停额度查询") }
            if s.codexQuotaStatus == .unavailable {
                if let at = account?.updatedAt { return (.warning, "Codex · \(Fmt.relative(at, now: now))读数 · 在线同步失败") }
                return (.warning, "Codex · 在线同步失败")
            }
        }
        if family.auth.contains(where: { $0.mode == .expired && account?.clients.contains($0.client) == true }) {
            return (.warning, "\(source) 登录已过期 · 额度待更新")
        }
        switch family.quotaReadStatus(selectedID: selectedID, now: now) {
        case .none:
            return (.ok, "本机用量 · 随日志更新")
        case .waiting:
            return (.warning, "\(source) 额度待更新")
        case .stale(let at):
            return (.warning, "\(source) · \(Fmt.relative(at, now: now))读数 · 非实时")
        case .current(let at):
            let suffix = account?.clients == [.claudeCode] ? "随回复同步" : "已同步"
            return (.ok, "\(source) · \(Fmt.relative(at, now: now))更新 · \(suffix)")
        }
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
