import AppKit
import Network
import UserNotifications
import TokPulseCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var engine: MonitorEngine!
    private var statusController: StatusItemController!
    private var settingsController: SettingsWindowController!
    private let pathMonitor = NWPathMonitor()
    private let updates = UpdateController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // no Dock icon
        let helper = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("tokpulse-statusline").path
        engine = MonitorEngine(helperPath: helper.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil })
        settingsController = SettingsWindowController(engine: engine, updates: updates)
        statusController = StatusItemController(engine: engine, openSettings: { [weak self] in self?.settingsController.show() },
                                                checkForUpdates: { [weak self] in self?.updates.checkManually() })
        engine.alertHandler = { Notifier.post($0) }
        engine.start()
        updates.start()

        // The updater keeps the previous bundle until the replacement reaches this point.
        if let index = CommandLine.arguments.firstIndex(of: "--update-ready"), index + 1 < CommandLine.arguments.count {
            try? Data().write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]), options: .atomic)
        }

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.engine.pause() }
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.engine.resume() }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.engine.isOnline = path.status == .satisfied }
        }
        pathMonitor.start(queue: DispatchQueue(label: "tokpulse.net", qos: .utility))

        if ProcessInfo.processInfo.environment["TOKPULSE_PERF"] != nil {
            // Perf script: open at +20 s (after the initial index), close at +30 s, reopen at +40 s, close at +45 s.
            for (t, open) in [(20.0, true), (30.0, false), (40.0, true), (45.0, false)] {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    if open { self.statusController.showPanel() } else { self.statusController.hidePanel() }
                    NSLog("TOKPULSE_PERF event=%@", open ? "open" : "close")
                }
            }
        }
        if CommandLine.arguments.contains("--open-panel") {
            // Diagnostics only: open once at launch; TOKPULSE_STICKY keeps it open for screenshots.
            let sticky = ProcessInfo.processInfo.environment["TOKPULSE_STICKY"] != nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.statusController.showPanel(sticky: sticky) }
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}


/// Low-quota system notifications (UserNotifications). Permission is requested the first time it is needed.
enum Notifier {
    static func requestAuthorization(_ then: (() -> Void)? = nil) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { then?() }
        }
    }

    static func post(_ alerts: [QuotaAlert]) {
        guard !alerts.isEmpty else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let send = {
                for a in alerts {
                    let c = UNMutableNotificationContent()
                    c.title = "TOKPULSE · \(a.title)"
                    c.body = a.body
                    c.sound = a.level == .critical ? .default : nil
                    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: a.key, content: c, trigger: nil))
                }
            }
            switch settings.authorizationStatus {
            case .authorized, .provisional: send()
            case .notDetermined: requestAuthorization(send)
            default: break   // user declined: stay silent (colour still changes)
            }
        }
    }
}
