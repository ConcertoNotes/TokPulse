import XCTest
@testable import TokPulseCore

final class ClientQuotaTests: XCTestCase {
    func testReportedPercentAndResetArePreserved() throws {
        let observed = Date(timeIntervalSince1970: 1_797_000_000)
        let input = Data("""
        {
          "status": "available",
          "windows": [
            {"id": "limit5h", "label": "5 小时", "usedPercent": 37.5, "resetAt": "2026-12-12T00:00:00Z", "minutes": 300},
            {"id": "limit7d", "label": "7 天", "usedPercent": 0, "minutes": 10080},
            {"id": "bad", "label": "Invalid", "usedPercent": 103}
          ]
        }
        """.utf8)
        let reading = ClientQuotaQuery.parse(input, family: .kimi, now: observed)
        XCTAssertEqual(reading.status, .available)
        XCTAssertEqual(reading.windows.map(\.remainingPercent), [62.5, 100])
        let first = try XCTUnwrap(reading.windows.first)
        XCTAssertEqual(first.source, .kimiClient)
        XCTAssertEqual(first.windowMinutes, 300)
        let reset = try XCTUnwrap(first.resetsAt)
        XCTAssertEqual(reading.readStatus(now: observed), .current(observed))
        XCTAssertEqual(reading.readStatus(now: reset + 1), .waiting)
    }

    func testMissingQuotaIsDistinctFromZeroAndUnlimited() {
        let input = Data("""
        {
          "status": "available",
          "windows": [
            {"id": "zero", "label": "余额", "remainingCount": "0"},
            {"id": "chat", "label": "聊天", "unlimited": true},
            {"id": "unknown", "label": "未知"}
          ]
        }
        """.utf8)
        let now = Date()
        let reading = ClientQuotaQuery.parse(input, family: .copilot, now: now)
        XCTAssertTrue(reading.windows.isEmpty)
        XCTAssertEqual(reading.counts.map(\.remaining), ["0", nil])
        XCTAssertEqual(reading.readStatus(now: now + 1801), .stale(now))
        let signedOut = Data(#"{"status":"signInRequired"}"#.utf8)
        XCTAssertEqual(ClientQuotaQuery.parse(signedOut, family: .gemini, now: now).status, .signInRequired)
        XCTAssertEqual(ClientQuotaQuery.parse(signedOut, family: .cursor, now: now).status, .manual)
    }

    func testPollingAfterResetAndRecoveryWithoutOverlappingReads() throws {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let reset = now + 80
        var poll = ClientQuotaPoll()
        XCTAssertNil(poll.dueAt(interval: 0, recoveredAt: nil, now: now))
        XCTAssertTrue(poll.begin(now: now, manual: false, interval: 300, recoveredAt: nil))
        XCTAssertFalse(poll.begin(now: now + 40, manual: true, interval: 300, recoveredAt: nil))
        let window = QuotaWindow(id: "5h", label: "5 小时", usedPercent: 90.5, resetsAt: reset,
                                 windowMinutes: 300, observedAt: now + 1, source: .kimiClient)
        poll.finish(.init(status: .available, windows: [window], observedAt: window.observedAt))
        XCTAssertEqual(poll.dueAt(interval: 300, recoveredAt: nil, now: now + 2), reset + 3)
        XCTAssertEqual(poll.dueAt(interval: 300, recoveredAt: now + 10, now: now + 10), now + 30)
        XCTAssertTrue(poll.begin(now: reset + 3, manual: false, interval: 300, recoveredAt: nil))
        poll.finish(.init(status: .unavailable))
        let cached = try XCTUnwrap(poll.reading)
        XCTAssertEqual(cached.status, .unavailable)
        XCTAssertEqual(cached.observedAt, window.observedAt)
        XCTAssertEqual(cached.windows, [window])
        XCTAssertEqual(cached.readStatus(now: reset + 4), .waiting)
        XCTAssertNil(cached.healthAccount(family: .kimi, now: now + 20))
        XCTAssertEqual(poll.dueAt(interval: 300, recoveredAt: nil, now: reset + 4), reset + 63)
        XCTAssertTrue(poll.begin(now: reset + 63, manual: false, interval: 300, recoveredAt: nil))
        poll.finish(.init(status: .signInRequired))
        XCTAssertFalse(try XCTUnwrap(poll.reading).hasReading)
    }

    func testCodexSeparatePoolsAndPastResetReturnedByServer() throws {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let data = Data("""
        {
          "rateLimits": {"limitId": "codex", "primary": {"usedPercent": 91}},
          "rateLimitsByLimitId": {
            "codex": {"planType": "plus", "primary": {"usedPercent": 80, "windowDurationMins": 300, "resetsAt": 1796999999}},
            "extra": {"limitName": "Extra Model", "primary": {"usedPercent": 45, "windowDurationMins": 300}}
          }
        }
        """.utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let parsed = CodexAppServer.rateLimits(object, at: now)
        XCTAssertEqual(parsed.plan, "plus")
        XCTAssertEqual(parsed.windows.map(\.id), ["primary", "extra:primary"])
        XCTAssertEqual(parsed.windows.map(\.usedPercent), [80, 45])
        XCTAssertTrue(try XCTUnwrap(parsed.windows.first).isAwaitingUpdate(now: now))
        let log = CodexLineParser.rateLimits(["limit_id": "extra", "primary": ["used_percent": 95.0]], at: now)
        XCTAssertEqual(log?.windows.first?.id, "extra:primary")
    }

    func testGeminiClientDiagnosticsDoNotCorruptQuotaResponse() throws {
        guard let node = ProcessRunner.locate("node", home: FileManager.default.homeDirectoryForCurrentUser) else {
            throw XCTSkip("The CLI quota bridge requires Node.js")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent(".local/bin", isDirectory: true)
        let bundle = root.appendingPathComponent("gemini/bundle", isDirectory: true)
        for dir in [bin, bundle] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data(#"{"name":"@google/gemini-cli","type":"module"}"#.utf8).write(to: bundle.deletingLastPathComponent().appendingPathComponent("package.json"))
        let cli = bundle.appendingPathComponent("gemini.js")
        try Data("#!/usr/bin/env node\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("gemini"), withDestinationURL: cli)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("node"), withDestinationURL: URL(fileURLWithPath: node))
        let module = #"""
        export const AuthType = { LOGIN_WITH_GOOGLE: "oauth" };
        export const Storage = { getGlobalSettingsPath: () => "/nonexistent" };
        export class CodeAssistServer { retrieveUserQuota() {} }
        class FatalAuthenticationError extends Error {}
        export async function getOauthClient() {
          process.stdout.write("Authentication diagnostic\n");
          throw new FatalAuthenticationError();
        }
        """#
        try Data(module.utf8).write(to: bundle.appendingPathComponent("core-TEST.js"))
        XCTAssertEqual(ClientQuotaQuery.read(.gemini, home: root).status, .signInRequired)
    }
}
