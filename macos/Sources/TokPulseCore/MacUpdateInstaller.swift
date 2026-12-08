import Foundation

/// All heavy work completes while the old app is still running. A copy of our CLI, outside
/// the application bundle, waits for this exact process to exit before swapping directories.
public enum MacUpdateInstaller {
    public struct Plan: Codable, Sendable {
        public let version: String
        public let target: URL
        public let staged: URL
        public let backup: URL
        public let workspace: URL
        public let parentPID: Int32
        public var file: URL { workspace.appendingPathComponent("plan.json") }
        public var ready: URL { workspace.appendingPathComponent("helper-ready") }
        public var launched: URL { workspace.appendingPathComponent("app-ready") }
    }

    public static func prepare(_ update: GitHubUpdate, target: URL, updatesDirectory: URL,
                               progress: @escaping @Sendable (UpdateProgress) -> Void) async throws -> Plan {
        let fm = FileManager.default
        let target = target.standardizedFileURL
        let parent = target.deletingLastPathComponent()
        guard target.pathExtension == "app", !target.path.hasPrefix("/Volumes/"), !target.path.contains("/AppTranslocation/"),
              target.resolvingSymlinksInPath() == target, fm.isWritableFile(atPath: parent.path) else { throw UpdateError.notWritable }
        let currentInfo = try PropertyListSerialization.propertyList(from: Data(contentsOf: target.appendingPathComponent("Contents/Info.plist")), format: nil) as? [String: Any]
        guard currentInfo?["CFBundleIdentifier"] as? String == "app.tokpulse.monitor" else { throw UpdateError.invalidPackage }
        let id = UUID().uuidString
        let work = updatesDirectory.appendingPathComponent(id, isDirectory: true)
        let container = parent.appendingPathComponent(".tokpulse-update-\(id)", isDirectory: true)
        let plan = Plan(version: update.version, target: target, staged: container.appendingPathComponent("TokPulse.app"),
                        backup: container.appendingPathComponent("Previous.app"), workspace: work, parentPID: getpid())
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try fm.createDirectory(at: container, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let package = try await UpdateDownload.package(update, into: work, progress: progress)
            progress(UpdateProgress("正在准备安装…"))
            let mount = work.appendingPathComponent("volume", isDirectory: true)
            try fm.createDirectory(at: mount, withIntermediateDirectories: false)
            do {
                guard try await UpdateProcess.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen",
                    "-mountpoint", mount.path, package.path]) == 0 else { throw UpdateError.invalidPackage }
                try Task.checkCancellation()
                try fm.copyItem(at: mount.appendingPathComponent("TokPulse.app"), to: plan.staged)
                try await validateBundle(plan.staged, version: plan.version)
            } catch {
                // Cleanup must run even if the task was cancelled while mounting or copying.
                _ = await Task.detached { try? await UpdateProcess.run("/usr/bin/hdiutil", ["detach", mount.path]) }.value
                throw error
            }
            let detached = await Task.detached { try? await UpdateProcess.run("/usr/bin/hdiutil", ["detach", mount.path]) }.value
            guard detached == 0 else { throw UpdateError.install }
            try Task.checkCancellation()
            try JSONEncoder().encode(plan).write(to: plan.file, options: .atomic)
            return plan
        } catch {
            try? fm.removeItem(at: container)
            try? fm.removeItem(at: work)
            throw error
        }
    }

    public static func startHelper(_ plan: Plan, currentBundle: URL) async throws {
        let fm = FileManager.default
        let helper = plan.workspace.appendingPathComponent("tokpulse-updater")
        try fm.copyItem(at: currentBundle.appendingPathComponent("Contents/MacOS/tokpulse-cli"), to: helper)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let process = Process()
        process.executableURL = helper
        process.arguments = ["apply-update", "--plan", plan.file.path]
        process.currentDirectoryURL = plan.workspace
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            let deadline = Date().addingTimeInterval(10)
            while !fm.fileExists(atPath: plan.ready.path) {
                guard process.isRunning, Date() < deadline else { throw UpdateError.helper }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    public static func discard(_ plan: Plan) {
        try? FileManager.default.removeItem(at: plan.staged.deletingLastPathComponent())
        try? FileManager.default.removeItem(at: plan.workspace)
    }

    static func validateBundle(_ bundle: URL, version: String) async throws {
        let data = try Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard info?["CFBundleIdentifier"] as? String == "app.tokpulse.monitor",
              info?["CFBundleShortVersionString"] as? String == version,
              info?["CFBundleExecutable"] as? String == "TokPulse",
              FileManager.default.isExecutableFile(atPath: bundle.appendingPathComponent("Contents/MacOS/TokPulse").path),
              try await UpdateProcess.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path]) == 0 else {
            throw UpdateError.invalidPackage
        }
    }

    public static func apply(planFile: URL) async -> Int32 {
        guard let data = try? Data(contentsOf: planFile), let plan = try? JSONDecoder().decode(Plan.self, from: data),
              plan.parentPID > 1, plan.parentPID != getpid(), plan.file.standardizedFileURL == planFile.standardizedFileURL,
              plan.staged.deletingLastPathComponent() == plan.backup.deletingLastPathComponent(),
              plan.staged.deletingLastPathComponent().deletingLastPathComponent() == plan.target.deletingLastPathComponent(),
              plan.target != plan.staged, plan.target != plan.backup else { return 2 }
        let fm = FileManager.default
        do {
            try await validateBundle(plan.staged, version: plan.version)
            try Data().write(to: plan.ready, options: .atomic)
            let deadline = Date().addingTimeInterval(60)
            while kill(plan.parentPID, 0) == 0 {
                guard Date() < deadline else { throw UpdateError.timeout }
                try await Task.sleep(for: .milliseconds(100))
            }
            try await validateBundle(plan.staged, version: plan.version)
            try await swap(plan) { bundle in try await launch(bundle, acknowledgement: plan.launched) }
            try? fm.removeItem(at: plan.backup)
            try? fm.removeItem(at: plan.staged.deletingLastPathComponent())
            try? fm.removeItem(at: plan.workspace)
            return 0
        } catch {
            let detail = "自动更新未完成：\(error.localizedDescription)"
            try? detail.write(to: plan.workspace.appendingPathComponent("error.txt"), atomically: true, encoding: .utf8)
            // swap() restores the old directory before throwing. Never start a second app if
            // the original process did not actually quit.
            if kill(plan.parentPID, 0) != 0 { _ = try? launchProcess(plan.target, arguments: ["--update-failed"]) }
            return 1
        }
    }

    /// Testable transaction: a failed replacement or startup puts the original app back.
    static func swap(_ plan: Plan, launch: (URL) async throws -> Void) async throws {
        let fm = FileManager.default
        try fm.moveItem(at: plan.target, to: plan.backup)
        do {
            try fm.moveItem(at: plan.staged, to: plan.target)
            try await launch(plan.target)
        } catch {
            if fm.fileExists(atPath: plan.target.path) { try fm.moveItem(at: plan.target, to: plan.staged) }
            try fm.moveItem(at: plan.backup, to: plan.target)
            throw error
        }
    }

    private static func launchProcess(_ bundle: URL, arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = bundle.appendingPathComponent("Contents/MacOS/TokPulse")
        process.arguments = arguments; process.currentDirectoryURL = bundle.deletingLastPathComponent()
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private static func launch(_ bundle: URL, acknowledgement: URL) async throws {
        let process = try launchProcess(bundle, arguments: ["--update-ready", acknowledgement.path])
        let deadline = Date().addingTimeInterval(30)
        while !FileManager.default.fileExists(atPath: acknowledgement.path) {
            if !process.isRunning || Date() >= deadline {
                if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
                throw UpdateError.install
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
