import XCTest
@testable import TokPulseCore

final class LiveAuthTests: XCTestCase {
    func testCaptureUpdatesAuthAndIdentityWithoutRerunningCLI() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tokpulse-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = TokPulsePaths(home: root, appSupport: root.appendingPathComponent("app"))
        paths.ensureDirectories()
        try JSON.writeAtomically(["env": ["ANTHROPIC_AUTH_TOKEN": "fixture", "ANTHROPIC_BASE_URL": "https://proxy.example"]],
                                 to: paths.defaultClaudeConfigDir.appendingPathComponent("settings.json"))
        let executable = root.appendingPathComponent(".local/bin/claude")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nprintf '%s\\n' '{\"loggedIn\":true,\"authMethod\":\"oauth_token\",\"apiProvider\":\"firstParty\"}'\n"
            .write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let worker = EngineWorker(paths: paths, helperPath: nil)
        worker.settings.codexLiveQuery = false
        worker.settings.lowQuotaNotifications = false
        let initial = worker.bootstrap()
        XCTAssertEqual(initial.claude.auth.first?.mode, .thirdPartyApi)
        XCTAssertTrue(initial.claude.accounts.isEmpty)
        // Removing the fixture proves recompute does not need another child process.
        try FileManager.default.removeItem(at: executable)
        let captureFile = paths.statusLineDir.appendingPathComponent("session.json")
        var capture: [String: Any] = [
            "schema": "tokpulse.statusline/1", "session": "live", "configDir": paths.defaultClaudeConfigDir.path,
            "capturedAt": Date().timeIntervalSince1970, "env": [:] as [String: Any],
            "rateLimits": ["five_hour": ["usedPercentage": 20]],
        ]
        try JSON.writeAtomically(capture, to: captureFile)
        let observed = worker.recompute()
        XCTAssertEqual(observed.claude.auth.first?.mode, .mixedMode)
        XCTAssertEqual(observed.claude.accounts.first?.windows.first?.usedPercent, 20)
        XCTAssertNil(observed.claude.accounts.first?.identity.maskedEmail)
        XCTAssertTrue(observed.claude.auth.first?.notes.contains { $0.contains("配置文件显示为「第三方 API」") } == true)

        capture["rateLimits"] = [:] as [String: Any]
        capture["env"] = ["authToken": true, "baseUrlHost": "proxy.example"] as [String: Any]
        try JSON.writeAtomically(capture, to: captureFile)
        let api = worker.recompute()
        XCTAssertEqual(api.claude.auth.first?.mode, .thirdPartyApi)
        XCTAssertTrue(api.claude.accounts.isEmpty)
    }
}
