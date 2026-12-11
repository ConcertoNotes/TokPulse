import SwiftUI
import TokPulseCore

struct ClientQuotaCard: View {
    let engine: MonitorEngine
    let family: ProviderFamily

    private var reading: ClientQuotaReading? { engine.clientQuotas[family] }
    private var checking: Bool { engine.checkingClientQuotas.contains(family) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ToolIcon(family: family, size: 24)
                Text(family.usageName).font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                if checking { ProgressView().controlSize(.small).accessibilityLabel("正在查询额度") }
            }
            CardDivider()
            if let reading, reading.hasReading {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(spacing: 9) {
                        ForEach(Array(reading.windows.enumerated()), id: \.element.id) { index, window in
                            if index > 0 { CardDivider() }
                            QuotaBar(window: window, now: context.date, cached: reading.status != .available)
                        }
                        ForEach(Array(reading.counts.enumerated()), id: \.element.id) { index, count in
                            if !reading.windows.isEmpty || index > 0 { CardDivider() }
                            countRow(count, observedAt: reading.observedAt, now: context.date, cached: reading.status != .available)
                        }
                    }
                }
                if reading.status == .unavailable {
                    Text("本次查询未成功，当前显示上次读数。")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
            } else {
                Text(message).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let help = family.quotaHelp {
                Link(destination: help.url) {
                    Label(help.title, systemImage: "arrow.up.right")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.coralDeep)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var message: String {
        if !family.hasStandaloneQuota {
            switch family {
            case .cursor: return "在 Cursor 账户页查看套餐和额度。本机可导入 CSV 查看 Token 用量。"
            case .dsh: return "在 DeepSeek Harness 的账户页查看余额。本机会话记录可在「用量」查看。"
            case .openCode: return "OpenCode Go 的订阅额度可在官方工作区查看。其他模型的额度由各提供商管理。"
            case .devin: return "在 Devin 账户的账单页查看 ACU 用量和剩余额度。"
            default: return "可在「用量」查看本机会话记录。"
            }
        }
        if !engine.isOnline { return "网络离线，恢复连接后可刷新额度。" }
        if checking { return "正在通过官方客户端读取额度…" }
        switch reading?.status {
        case .clientMissing:
            return "未找到 \(family.usageName) 的命令行客户端。安装并登录后，点右上角刷新。"
        case .runtimeMissing:
            return "找不到 Node.js。安装 Node.js 22 或更新版本后，点右上角刷新。"
        case .signInRequired:
            return "请在 \(family.usageName) 中登录官方账号，再点右上角刷新。"
        case .apiMode:
            return "当前使用 API 或云项目认证。请在服务商的控制台查看此账户的额度。"
        case .unsupportedVersion:
            return "当前客户端版本未提供可读取的额度。更新官方客户端后再试。"
        case .noQuota:
            return "官方客户端未返回可显示的额度窗口。"
        case .unavailable:
            return "暂时无法读取额度。可在官方客户端确认登录状态，再点刷新。"
        default:
            return engine.settings.refreshIntervalMinutes > 0 ? "等待后台同步额度…" : "点右上角刷新，读取当前额度。"
        }
    }

    private func countRow(_ count: ClientQuotaReading.Count, observedAt: Date?, now: Date, cached: Bool) -> some View {
        let waiting = count.resetsAt.map { $0 <= now } == true
        let stale = cached || now.timeIntervalSince(observedAt ?? now) > 30 * 60
        let remaining = count.remaining.flatMap(UInt64.init)
        let level: HealthLevel = remaining == 0 ? .critical : .ok
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(count.label).font(.system(size: 11.5, weight: .medium))
                Spacer()
                Text(waiting ? "等待更新" : remaining.map { "剩余 \($0.formatted())" } ?? "不限量")
                    .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(waiting || stale ? Color.secondary : Theme.color(level))
            }
            if let reset = count.resetsAt {
                Text(waiting ? "已到重置时间" : "\(Fmt.countdown(to: reset, now: now)) · \(Fmt.resetClock(reset, now: now))")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
    }
}
