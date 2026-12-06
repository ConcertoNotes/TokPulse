import SwiftUI
import AppKit
import ServiceManagement
import TokPulseCore

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?
    private let engine: MonitorEngine
    private let updates: UpdateController
    init(engine: MonitorEngine, updates: UpdateController) {
        self.engine = engine
        self.updates = updates
    }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 520),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "TOKPULSE 设置"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        // Rebuild content each time; the window holds nothing while closed.
        window?.contentView = NSHostingView(rootView: SettingsView(engine: engine, updates: updates))
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct SettingsView: View {
    @Bindable var engine: MonitorEngine
    let updates: UpdateController
    @State private var dirs: [URL] = []
    @State private var pendingInstall: URL?
    @State private var message: String?
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section("健康状态") {
                Toggle("使用最紧张的已知额度决定整体颜色", isOn: $engine.settings.healthUsesTightestWindow)
                Stepper("琥珀色阈值：剩余 ≤ \(Int(engine.settings.warningBelowPercent))%", value: $engine.settings.warningBelowPercent, in: 15...60, step: 5)
                Stepper("红色阈值：剩余 < \(Int(engine.settings.criticalBelowPercent))%", value: $engine.settings.criticalBelowPercent, in: 1...25, step: 1)
                Text("外接 API 模式不会改变健康颜色；没有可靠额度数据时显示灰色。").font(.caption).foregroundStyle(.secondary)
            }
            Section("刷新与通知") {
                Picker("后台刷新频率", selection: $engine.settings.refreshIntervalMinutes) {
                    ForEach(AppSettings.refreshChoices, id: \.self) { m in Text(m == 0 ? "仅手动" : "每 \(m) 分钟").tag(m) }
                }
                Toggle("额度变为琥珀色 / 红色时发送系统通知", isOn: $engine.settings.lowQuotaNotifications)
                    .onChange(of: engine.settings.lowQuotaNotifications) { _, on in if on { Notifier.requestAuthorization() } }
                Text("Claude Code 额度由状态栏实时推送，不需要轮询；后台刷新只影响 Codex 官方接口查询和本地文件检查。每个额度窗口每个周期最多提醒两次（琥珀、红色各一次）。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("菜单栏") {
                Toggle("在图标旁显示今日 Token（如 13.1M）", isOn: $engine.settings.menuBarShowsTokens)
            }
            Section("认证检测") {
                Toggle("检查桌面/文稿/下载中项目的 .claude 认证覆盖", isOn: $engine.settings.scanProtectedProjectFolders)
                Text("开启后 macOS 会询问一次文件夹访问权限。只读取 settings 中的认证相关键名，不读取其他文件。").font(.caption).foregroundStyle(.secondary)
            }
            Section {
                ForEach(dirs, id: \.path) { d in
                    StatusLineRow(engine: engine, dir: d, onRequestInstall: { pendingInstall = d }, onMessage: { message = $0 })
                }
                Text("启用后，Claude Code 每次刷新状态栏时把 rate_limits 中的额度百分比和重置时间写入本地（只保存这几个字段）。已有状态栏命令会被完整保留并继续运行；关闭时原样恢复。")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Claude Code 状态栏集成（可选）") }
            Section("Codex") {
                Toggle("ChatGPT 登录时通过 codex app-server 按需读取额度", isOn: $engine.settings.codexLiveQuery)
                Text("仅在检测到 ChatGPT 登录时启动，最多每 5 分钟一次，失败后指数退避；API 模式下从不调用。").font(.caption).foregroundStyle(.secondary)
            }
            Section("通用") {
                HStack {
                    Text("当前版本 \(updates.installedVersion ?? "—")")
                    Spacer()
                    Button(updates.isChecking ? "正在检查…" : "检查更新…", action: updates.checkManually)
                        .disabled(updates.isChecking)
                }
                Toggle("登录时启动", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                        catch { message = "无法更改登录项：\(error.localizedDescription)"; launchAtLogin = !on }
                    }
                HStack {
                    Button("打开数据目录") { NSWorkspace.shared.open(engine.paths.appSupport) }
                    Spacer()
                    Button("退出 TOKPULSE") { NSApp.terminate(nil) }
                }
            }
            if let message { Text(message).font(.caption).foregroundStyle(.orange) }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 560)
        .onAppear { engine.configDirs { dirs = $0 } }
        .alert("启用 Claude Code 状态栏集成？", isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } })) {
            Button("同意并启用") {
                if let d = pendingInstall {
                    do { try engine.installStatusLine(configDir: d); message = "已启用：\(d.path)/settings.json（原文件已备份）" }
                    catch { message = error.localizedDescription }
                }
                pendingInstall = nil
            }
            Button("取消", role: .cancel) { pendingInstall = nil }
        } message: {
            Text("""
            将修改 \(pendingInstall?.appendingPathComponent("settings.json").path ?? "") 中的 statusLine.command，指向 TOKPULSE 的小型辅助程序。
            • 只保存额度百分比、重置时间、认证方式标记，不保存会话内容与密钥
            • 原有状态栏命令会被保留并继续输出
            • 修改前自动备份原文件，可随时在此关闭并恢复
            """)
        }
    }
}

struct StatusLineRow: View {
    let engine: MonitorEngine
    let dir: URL
    var onRequestInstall: () -> Void
    var onMessage: (String) -> Void
    @State private var state: StatusLineInstaller.InstallState = .notInstalled

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(dir.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~"))
                    .font(.system(size: 12, weight: .medium))
                Text(stateText).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            switch state {
            case .installed, .inconsistent:
                Button("关闭并恢复") {
                    do { try engine.uninstallStatusLine(configDir: dir); onMessage("已恢复原状态栏配置"); refresh() }
                    catch { onMessage(error.localizedDescription) }
                }
            case .notInstalled:
                Button("启用…") { onRequestInstall() }
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: engine.snapshot?.statusLine) { refresh() }
    }

    private var stateText: String {
        switch state {
        case .installed(let chained): return chained ? "已启用 · 正在串联原有状态栏" : "已启用"
        case .inconsistent: return "配置不一致，建议关闭后重新启用"
        case .notInstalled: return "未启用"
        }
    }
    private func refresh() { state = engine.statusLineState(configDir: dir) }
}
