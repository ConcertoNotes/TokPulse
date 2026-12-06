import AppKit
import Observation
import TokPulseCore

@MainActor
@Observable
final class UpdateController {
    let installedVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    private(set) var isChecking = false
    private var manualFeedback = false
    private let offeredVersionKey = "lastOfferedUpdateVersion"

    func start() {
        guard installedVersion != nil else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            while self != nil && !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: .seconds(12 * 3600))
            }
        }
    }

    func checkManually() {
        manualFeedback = true
        Task { await check() }
    }

    private func check() async {
        guard !isChecking else { return }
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
            alert.informativeText = "当前版本 \(installedVersion)。要打开 GitHub 下载新的 Mac 安装包吗？"
            alert.addButton(withTitle: "下载更新")
            alert.addButton(withTitle: "稍后").keyEquivalent = "\u{1b}"
            NSApp.activate(ignoringOtherApps: true)
            let download = alert.runModal() == .alertFirstButtonReturn
            defaults.set(update.version, forKey: offeredVersionKey)
            if download && !NSWorkspace.shared.open(update.downloadURL) {
                showMessage("无法打开下载链接", detail: "可以在 GitHub Releases 下载 Mac 安装包。", showReleases: true)
            }
        } catch {
            if manualFeedback {
                let detail = (error as? GitHubUpdate.CheckError)?.localizedDescription ?? GitHubUpdate.CheckError.unavailable.localizedDescription
                showMessage("无法检查更新", detail: detail, showReleases: true)
            }
        }
    }

    private func showMessage(_ title: String, detail: String, showReleases: Bool = false) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "好")
        if showReleases { alert.addButton(withTitle: "打开 Releases") }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(GitHubUpdate.releasesPage) }
    }
}
