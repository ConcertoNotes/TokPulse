import AppKit
import Observation
import SwiftUI
import TokPulseCore

@MainActor
@Observable
final class UpdateController {
    let installedVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    private(set) var isChecking = false
    private(set) var isUpdating = false
    private(set) var canCancel = false
    private(set) var progress = UpdateProgress("正在准备更新…")
    var isBusy: Bool { isChecking || isUpdating }
    var buttonTitle: String { isUpdating ? "正在更新…" : isChecking ? "正在检查…" : "检查更新…" }
    private var installationTask: Task<Void, Never>?
    private var progressWindow: NSWindow?
    private var manualFeedback = false
    private let offeredVersionKey = "lastOfferedUpdateVersion"

    func start() {
        guard installedVersion != nil else { return }
        if CommandLine.arguments.contains("--update-failed") {
            DispatchQueue.main.async { [weak self] in
                self?.showMessage("更新未完成", detail: "已重新打开原版本，可以继续使用并稍后重试。更新日志保存在数据目录的 updates 文件夹。")
            }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            while self != nil && !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: .seconds(12 * 3600))
            }
        }
    }

    func checkManually() {
        if isUpdating { progressWindow?.makeKeyAndOrderFront(nil); return }
        manualFeedback = true
        Task { await check() }
    }

    private func check() async {
        guard !isBusy else { return }
        isChecking = true
        defer { isChecking = false; manualFeedback = false }

        do {
            guard let installedVersion else { throw GitHubUpdate.CheckError.unknownVersion }
            guard let update = try await GitHubUpdate.check(currentVersion: installedVersion) else {
                if manualFeedback { showMessage("已是最新版本", detail: "当前版本 \(installedVersion)") }
                return
            }
            let defaults = UserDefaults.standard
            guard manualFeedback || defaults.string(forKey: offeredVersionKey) != update.version else { return }

            let alert = NSAlert()
            alert.messageText = "发现 TOKPULSE \(update.version)"
            alert.informativeText = "当前版本 \(installedVersion)。将自动下载并安装新版，完成后重新启动。设置和用量记录会保留。"
            alert.addButton(withTitle: "更新并重启")
            alert.addButton(withTitle: "稍后").keyEquivalent = "\u{1b}"
            NSApp.activate(ignoringOtherApps: true)
            let download = alert.runModal() == .alertFirstButtonReturn
            defaults.set(update.version, forKey: offeredVersionKey)
            if download { beginInstall(update) }
        } catch {
            if manualFeedback {
                let detail = (error as? GitHubUpdate.CheckError)?.localizedDescription ?? GitHubUpdate.CheckError.unavailable.localizedDescription
                showMessage("无法检查更新", detail: detail)
            }
        }
    }

    private func beginInstall(_ update: GitHubUpdate) {
        isUpdating = true; canCancel = true
        progress = UpdateProgress("正在准备更新…")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 370, height: 170), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "更新 TOKPULSE"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: UpdateProgressView(updates: self))
        window.center(); window.makeKeyAndOrderFront(nil)
        progressWindow = window
        installationTask = Task { [self] in
            var prepared: MacUpdateInstaller.Plan?
            do {
                let plan = try await MacUpdateInstaller.prepare(update, target: Bundle.main.bundleURL,
                    updatesDirectory: TokPulsePaths().appSupport.appendingPathComponent("updates")) { [weak self] value in
                        Task { @MainActor in self?.progress = value }
                    }
                prepared = plan
                try Task.checkCancellation()
                canCancel = false
                progress = UpdateProgress("安装包已就绪，正在重新启动…")
                try await MacUpdateInstaller.startHelper(plan, currentBundle: Bundle.main.bundleURL)
                NSApp.terminate(nil)
            } catch {
                if let prepared { MacUpdateInstaller.discard(prepared) }
                progressWindow?.close(); progressWindow = nil
                isUpdating = false; canCancel = false
                if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    showMessage("更新未完成", detail: "\(error.localizedDescription)\n当前版本可以继续使用。")
                }
            }
            installationTask = nil
        }
    }

    func cancelUpdate() { if canCancel { installationTask?.cancel() } }

    private func showMessage(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

private struct UpdateProgressView: View {
    let updates: UpdateController
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(updates.progress.message).font(.headline)
            if let fraction = updates.progress.fraction {
                ProgressView(value: fraction)
                Text("\(Int(fraction * 100))% · 下载完成后自动安装并重启").font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
                Text("设置和用量记录会保留").font(.caption).foregroundStyle(.secondary)
            }
            HStack { Spacer(); Button("取消", action: updates.cancelUpdate).disabled(!updates.canCancel) }
        }
        .padding(24).frame(width: 370, height: 170)
    }
}
