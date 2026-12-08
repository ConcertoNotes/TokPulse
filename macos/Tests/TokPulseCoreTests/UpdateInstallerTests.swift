import XCTest
@testable import TokPulseCore

final class UpdateInstallerTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("tokpulse-update-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testChecksumsRejectMissingMalformedAndDuplicateEntries() throws {
        let hash = String(repeating: "a", count: 64)
        XCTAssertEqual(try UpdateDownload.checksum(in: "\(hash)  app.dmg\n", name: "app.dmg"), hash)
        XCTAssertEqual(try UpdateDownload.checksum(in: "\(hash.uppercased()) *app.dmg\r\n", name: "app.dmg"), hash)
        for manifest in ["\(hash)  other.dmg", "bad  app.dmg", "\(hash)  app.dmg\n\(hash)  app.dmg"] {
            XCTAssertThrowsError(try UpdateDownload.checksum(in: manifest, name: "app.dmg"))
        }
        let file = root.appendingPathComponent("file")
        try Data("abc".utf8).write(to: file)
        XCTAssertEqual(try UpdateDownload.sha256(file), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func plan() throws -> MacUpdateInstaller.Plan {
        let container = root.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let result = MacUpdateInstaller.Plan(version: "0.1.6", target: root.appendingPathComponent("TokPulse.app"),
            staged: container.appendingPathComponent("new.app"), backup: container.appendingPathComponent("old.app"), workspace: root,
            parentPID: 999999)
        for (url, value) in [(result.target, "old"), (result.staged, "new")] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try value.write(to: url.appendingPathComponent("version"), atomically: true, encoding: .utf8)
        }
        return result
    }

    func testSwapKeepsBackupUntilNewAppStarts() async throws {
        let plan = try plan()
        try await MacUpdateInstaller.swap(plan) { installed in
            XCTAssertEqual(try String(contentsOf: installed.appendingPathComponent("version")), "new")
            XCTAssertEqual(try String(contentsOf: plan.backup.appendingPathComponent("version")), "old")
        }
        XCTAssertEqual(try String(contentsOf: plan.target.appendingPathComponent("version")), "new")
    }

    func testStartupFailureRollsBackOriginalApp() async throws {
        let plan = try plan()
        do {
            try await MacUpdateInstaller.swap(plan) { _ in throw UpdateError.install }
            XCTFail("Expected startup failure")
        } catch { }
        XCTAssertEqual(try String(contentsOf: plan.target.appendingPathComponent("version")), "old")
        XCTAssertEqual(try String(contentsOf: plan.staged.appendingPathComponent("version")), "new")
    }

    func testMissingStageRestoresOriginalApp() async throws {
        let plan = try plan()
        try FileManager.default.removeItem(at: plan.staged)
        do {
            try await MacUpdateInstaller.swap(plan) { _ in XCTFail("Must not launch") }
            XCTFail("Expected missing package failure")
        } catch { }
        XCTAssertEqual(try String(contentsOf: plan.target.appendingPathComponent("version")), "old")
    }

    func testUpdateProcessCancelsAndTimesOut() async throws {
        let start = Date()
        do {
            _ = try await UpdateProcess.run("/bin/sleep", ["30"], timeout: 0.1)
            XCTFail("Expected timeout")
        } catch { XCTAssertTrue(error is UpdateError) }
        let task = Task { try await UpdateProcess.run("/bin/sleep", ["30"]) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testBundleValidationRejectsWrongVersionIdentityAndDamagedSignature() async throws {
        let bundle = root.appendingPathComponent("fixture.app")
        let binary = bundle.appendingPathComponent("Contents/MacOS/TokPulse")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binary)
        var info = ["CFBundleIdentifier": "app.tokpulse.monitor", "CFBundleShortVersionString": "0.1.6",
                    "CFBundleExecutable": "TokPulse", "CFBundlePackageType": "APPL"]
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        func saveInfo() throws { try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: plist) }
        try saveInfo()
        let signed = try await UpdateProcess.run("/usr/bin/codesign", ["--force", "--sign", "-", bundle.path])
        XCTAssertEqual(signed, 0)
        try await MacUpdateInstaller.validateBundle(bundle, version: "0.1.6")
        do { try await MacUpdateInstaller.validateBundle(bundle, version: "0.1.7"); XCTFail("Wrong version accepted") } catch { }
        info["CFBundleIdentifier"] = "some.other.app"
        try saveInfo()
        do { try await MacUpdateInstaller.validateBundle(bundle, version: "0.1.6"); XCTFail("Wrong identity accepted") } catch { }
        info["CFBundleIdentifier"] = "app.tokpulse.monitor"
        try saveInfo()
        let handle = try FileHandle(forWritingTo: binary)
        try handle.seekToEnd(); try handle.write(contentsOf: Data(repeating: 0, count: 512)); try handle.close()
        do { try await MacUpdateInstaller.validateBundle(bundle, version: "0.1.6"); XCTFail("Damaged signature accepted") } catch { }
    }

    func testRealGitHubDownloadAndDMGValidation() async throws {
        guard ProcessInfo.processInfo.environment["TOKPULSE_TEST_UPDATE_DOWNLOAD"] == "1" else {
            throw XCTSkip("Opt-in live download and DMG validation")
        }
        let value = try await GitHubUpdate.check(currentVersion: "0.0.0")
        let update = try XCTUnwrap(value)
        let target = root.appendingPathComponent("TokPulse.app")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/Applications/TokPulse.app"), to: target)
        let plan = try await MacUpdateInstaller.prepare(update, target: target, updatesDirectory: root.appendingPathComponent("downloads"), progress: { _ in })
        defer { MacUpdateInstaller.discard(plan) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.staged.appendingPathComponent("Contents/MacOS/TokPulse").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path), "Preparation must leave the running copy untouched")
    }
}
