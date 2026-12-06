import SwiftUI
import Charts
import TokPulseCore

struct OverviewView: View {
    let engine: MonitorEngine
    let family: FamilySnapshot

    var body: some View {
        VStack(spacing: 9) {
            if let expired = family.auth.first(where: { $0.mode == .expired }) {
                StatusBanner(level: .warning, icon: "exclamationmark.circle", title: "官方账号登录已过期",
                             text: "上次额度快照已失效，请在 \(expired.client.displayName) 官方客户端重新登录。本地用量统计不受影响。")
            }
            if family.showQuotaSection {
                QuotaSection(engine: engine, family: family)
            }
            if let api = family.apiMode {
                ApiModeCard(info: api)
            }
            ForEach(mixedNotes, id: \.self) { n in
                StatusBanner(level: .warning, icon: "arrow.triangle.branch", title: "混合认证", text: n)
            }
            UsageCard(usage: family.usage)
            if isDisconnected {
                StatusBanner(level: .unknown, icon: "link", title: family.family == .claude ? "未连接 Claude 官方账号" : "未连接 Codex 官方账号",
                             text: "TOKPULSE 不负责登录。请在官方客户端中登录，或直接查看官方用量页面。", link: family.family)
            }
        }
    }

    private var mixedNotes: [String] {
        family.auth.filter { $0.mode == .mixedMode }.flatMap(\.notes)
    }

    private var isDisconnected: Bool {
        family.accounts.isEmpty && family.apiMode == nil &&
            family.auth.allSatisfy { $0.mode == .loggedOut || $0.mode == .unknown }
    }
}

// MARK: banners

struct StatusBanner: View {
    let level: HealthLevel
    let icon: String
    let title: String
    let text: String
    var link: ProviderFamily? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(level == .unknown ? Color.primary : Theme.textColor(level))
            Text(text).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let link { UsagePageLink(family: link) }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(tint: level == .unknown ? nil : Theme.color(level))
    }
}

// MARK: quota

struct QuotaSection: View {
    let engine: MonitorEngine
    let family: FamilySnapshot

    private var selected: AccountQuota {
        let id = engine.settings.selectedClaudeAccountId
        return family.accounts.first { $0.id == id } ?? family.accounts[0]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if family.accounts.count > 1 {
                // Simple account source switch — shown only when identities are reliably different.
                HStack(spacing: 6) {
                    ForEach(family.accounts) { a in
                        let on = a.id == selected.id
                        Button { engine.settings.selectedClaudeAccountId = a.id } label: {
                            Text(a.clients.map(\.shortName).joined(separator: " + "))
                                .font(.system(size: 11, weight: .semibold))
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(Capsule().fill(on ? Theme.coral.opacity(0.18) : Color.primary.opacity(0.05)))
                                .foregroundStyle(on ? Theme.coralDeep : Color.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }
            AccountCard(account: selected)
        }
    }
}

struct AccountCard: View {
    let account: AccountQuota

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                ToolIcon(family: account.family, size: 26)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(account.displayTitle).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                        if let plan = account.identity.planLabel {
                            Text(plan).font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Capsule().fill(Theme.coral))
                                .foregroundStyle(.white)
                        }
                    }
                    Text("官方订阅 · " + account.clients.map(\.displayName).joined(separator: " / "))
                        .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if account.windows.isEmpty {
                ForEach(account.notes, id: \.self) { NoteRow(icon: "info.circle", text: $0) }
                UsagePageLink(family: account.family)
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    VStack(spacing: 9) {
                        ForEach(account.windows) { w in QuotaBar(window: w, now: ctx.date) }
                    }
                }
                Divider().opacity(0.5)
                HStack(spacing: 4) {
                    let sources = Set(account.windows.map(\.source.label)).sorted().joined(separator: " + ")
                    Text("\(sources) · 更新于 \(Fmt.relative(account.updatedAt))")
                    Spacer()
                    UsagePageLink(family: account.family, compact: true)
                }
                .font(.system(size: 9.5))
                .foregroundStyle(Freshness.of(account.updatedAt) == .stale ? Theme.color(.warning) : .secondary)
                ForEach(account.notes, id: \.self) { NoteRow(icon: "info.circle", text: $0) }
            }
        }
        .padding(11)
        .card()
    }
}

struct QuotaBar: View {
    let window: QuotaWindow
    let now: Date

    var body: some View {
        let awaiting = window.isAwaitingUpdate(now: now)
        let remaining = window.remainingPercent
        // Older than 12 h: still shown, but grey — it no longer describes the present.
        let stale = now.timeIntervalSince(window.observedAt) > 12 * 3600
        let level: HealthLevel = awaiting || stale ? .unknown : .forRemaining(remaining)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(window.label).font(.system(size: 11.5, weight: .medium))
                Spacer()
                if awaiting {
                    Text("等待更新").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                } else {
                    Text("剩余 ").font(.system(size: 11)).foregroundStyle(.secondary)
                    + Text("\(Int(remaining.rounded()))%").font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(stale ? Color.secondary : Theme.color(level))
                }
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.07))
                    Capsule().fill(Theme.color(level))
                        .frame(width: max(5, g.size.width * (awaiting ? 0 : remaining / 100)))
                }
            }
            .frame(height: 6)
            HStack {
                if let r = window.resetsAt {
                    Text(awaiting ? "已于 \(Fmt.resetClock(r, now: now)) 重置，等待新数据" : "\(Fmt.countdown(to: r, now: now)) · \(Fmt.resetClock(r, now: now))")
                } else {
                    Text("重置时间未知")
                }
                Spacer()
                Text(stale ? "旧数据 · 已用 \(Int(window.usedPercent.rounded()))%" : "已用 \(Int(window.usedPercent.rounded()))%")
            }
            .font(.system(size: 9.5)).foregroundStyle(.secondary)
            QuotaTrend(window: window, now: now)
        }
    }
}

/// Sparkline of recent observations + "at the current pace…" projection (real observations only).
struct QuotaTrend: View {
    let window: QuotaWindow
    let now: Date

    var body: some View {
        let pts = window.history ?? []
        if pts.count >= 2 || forecastText != nil {
            HStack(alignment: .center, spacing: 8) {
                if pts.count >= 2 {
                    Chart(pts.indices, id: \.self) { i in
                        AreaMark(x: .value("t", pts[i].at), y: .value("used", pts[i].used))
                            .foregroundStyle(LinearGradient(colors: [Theme.coral.opacity(0.28), Theme.coral.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                            .interpolationMethod(.monotone)
                        LineMark(x: .value("t", pts[i].at), y: .value("used", pts[i].used))
                            .foregroundStyle(Theme.coral.opacity(0.85))
                            .lineStyle(StrokeStyle(lineWidth: 1.4))
                            .interpolationMethod(.monotone)
                    }
                    .chartYScale(domain: 0...100)
                    .chartXAxis(.hidden).chartYAxis(.hidden)
                    .frame(width: 70, height: 20)
                    .help("已用比例变化（\(pts.count) 个观测点）")
                }
                if let (text, level) = forecastText {
                    Text(text).font(.system(size: 9.5, weight: level == .unknown ? .regular : .medium))
                        .foregroundStyle(level == .unknown ? Color.secondary : Theme.textColor(level))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var forecastText: (String, HealthLevel)? {
        guard let f = window.forecast else { return nil }
        let rate = f.ratePerHour.map { String(format: " · 约 %.1f%%/小时", $0) } ?? ""
        switch f.kind {
        case .exhausted: return ("已用完", .critical)
        case .exhaustsBeforeReset:
            guard let eta = f.exhaustAt else { return nil }
            let left = eta.timeIntervalSince(now)
            return ("按当前速度约 \(Fmt.duration(left)) 后用完，早于重置\(rate)", left < 3600 ? .critical : .warning)
        case .safeUntilReset: return ("按当前速度，重置前不会用完\(rate)", .unknown)
        case .exhaustsAt:
            guard let eta = f.exhaustAt else { return nil }
            return ("按当前速度约 \(Fmt.duration(eta.timeIntervalSince(now))) 后用完\(rate)", .unknown)
        case .idle: return ("近期用量平稳", .unknown)
        case .staleData: return (window.history?.count ?? 0 >= 2 ? "数据较旧，暂不预测" : nil).map { ($0, .unknown) }
        case .insufficientData: return nil
        }
    }
}

struct UsagePageLink: View {
    let family: ProviderFamily
    var compact = false
    var body: some View {
        Link(destination: URL(string: family == .claude ? "https://claude.ai/settings/usage" : "https://chatgpt.com/codex/settings/usage")!) {
            HStack(spacing: 3) {
                Text(compact ? "官方用量" : "打开官方用量页面")
                Image(systemName: "arrow.up.right")
            }
            .font(.system(size: compact ? 10.5 : 11.5, weight: .medium))
            .foregroundStyle(Theme.coralDeep)
        }
    }
}

// MARK: API mode

struct ApiModeCard: View {
    let info: ApiModeInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                ToolIcon(family: info.client.family, size: 22)
                Text(info.mode == .cloudProvider ? info.label : info.mode.label).font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Circle().fill(Theme.color(.ok)).frame(width: 7, height: 7)
            }
            Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var subtitle: String {
        switch info.mode {
        case .thirdPartyApi: return "\(info.endpointHost ?? "自定义地址") · 自定义渠道"
        case .officialApiKey: return "\(info.endpointHost ?? "api.anthropic.com") · 按量计费"
        default: return "\(info.client.displayName) · 云服务商计费"
        }
    }
}

// MARK: usage

struct UsageCard: View {
    let usage: UsageSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("今日本机 Token 消耗").font(.system(size: 11)).foregroundStyle(.secondary)
            Text(Fmt.tokens(usage.today.total))
                .font(.system(size: 24, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.coral)
                .contentTransition(.numericText())
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("API 等值费用").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    Text(Fmt.usd(usage.todayCostUSD)).font(.system(size: 16, weight: .semibold, design: .rounded))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Text("输入缓存命中率").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    Text(Fmt.percent(usage.today.cacheHitRate)).font(.system(size: 16, weight: .semibold, design: .rounded))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider().opacity(0.5)
            VStack(spacing: 5) {
                KV("输入 Tokens", Fmt.tokensPrecise(usage.today.input))
                KV("缓存读取", Fmt.tokensPrecise(usage.today.cacheRead))
                KV("缓存写入", Fmt.tokensPrecise(usage.today.cacheWrite))
                KV("输出 Tokens", Fmt.tokensPrecise(usage.today.output))
            }
            if !usage.todayByModel.isEmpty {
                Divider().opacity(0.5)
                VStack(alignment: .leading, spacing: 5) {
                    Text("模型分布").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    ForEach(usage.todayByModel.prefix(2)) { m in
                        ModelRow(model: m, total: max(1, usage.today.total))
                    }
                }
            }
            if !usage.unpricedModels.isEmpty {
                Text("未知价格模型未计入费用: \(usage.unpricedModels.joined(separator: ", "))")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .card()
    }
}

struct KV: View {
    let k: String, v: String
    init(_ k: String, _ v: String) { self.k = k; self.v = v }
    var body: some View {
        HStack {
            Text(k).font(.system(size: 11.5)).foregroundStyle(.secondary)
            Spacer()
            Text(v).font(.system(size: 11.5, weight: .medium, design: .rounded)).monospacedDigit()
        }
    }
}

struct ModelRow: View {
    let model: ModelUsage; let total: Int64
    var body: some View {
        HStack(spacing: 8) {
            Text(model.model).font(.system(size: 10.5)).lineLimit(1).frame(width: 96, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.06))
                    Capsule().fill(Theme.coral.opacity(0.75))
                        .frame(width: max(3, g.size.width * Double(model.tokens.total) / Double(total)))
                }
            }
            .frame(height: 5)
            Text(Fmt.usd(model.costUSD)).font(.system(size: 11, design: .rounded)).foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
        }
    }
}

struct NoteRow: View {
    let icon: String; let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon).font(.system(size: 10.5)).foregroundStyle(.secondary).padding(.top, 1)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}

extension ClientKind {
    var shortName: String {
        switch self { case .claudeCode: "Code"; case .claudeDesktop: "Desktop"; case .codexCLI: "CLI"; case .codexDesktop: "Desktop" }
    }
}
