import Foundation
import CryptoKit

public struct UpdateProgress: Sendable {
    public let message: String
    public let fraction: Double?
    public init(_ message: String, fraction: Double? = nil) { self.message = message; self.fraction = fraction }
}

public enum UpdateError: LocalizedError {
    case download, checksum, invalidPackage, notWritable, helper, timeout, install
    public var errorDescription: String? {
        switch self {
        case .download: return "更新下载失败，请检查网络和 GitHub 登录后重试。"
        case .checksum: return "更新文件校验失败，已停止安装。请重新下载更新。"
        case .invalidPackage: return "更新包的版本、应用标识或签名校验失败，已停止安装。"
        case .notWritable: return "当前应用位置无法写入。请将 TOKPULSE 放到有写入权限的应用程序文件夹后重试。"
        case .helper: return "无法启动更新程序，当前版本已保留，请重试。"
        case .timeout: return "更新操作超时，当前版本已保留，请重试。"
        case .install: return "更新安装失败，已尝试恢复原版本。详情见数据目录的 updates 文件夹。"
        }
    }
}

/// Downloads through GitHub's asset API. Private repositories use gh's own authenticated
/// transport; no token is read by TOKPULSE or passed in a command line.
public enum UpdateDownload {
    public static func package(_ update: GitHubUpdate, into directory: URL,
                               progress: @escaping @Sendable (UpdateProgress) -> Void) async throws -> URL {
        progress(UpdateProgress("正在获取更新校验信息…"))
        let manifest = try await asset(update.checksums, update: update, into: directory, progress: { _ in })
        let expected = try checksum(in: String(contentsOf: manifest, encoding: .utf8), name: update.package.name)
        progress(UpdateProgress("正在下载更新…", fraction: 0))
        let file = try await asset(update.package, update: update, into: directory) {
            progress(UpdateProgress("正在下载更新…", fraction: $0))
        }
        try Task.checkCancellation()
        progress(UpdateProgress("正在校验更新文件…"))
        guard try sha256(file) == expected else { throw UpdateError.checksum }
        return file
    }

    static func checksum(in manifest: String, name: String) throws -> String {
        let matches = manifest.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { return nil }
            let file = parts[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "*"))
            guard file == name else { return nil }
            return String(parts[0]).lowercased()
        }
        guard matches.count == 1, let value = matches.first, value.count == 64,
              value.allSatisfy({ "0123456789abcdef".contains($0) }) else { throw UpdateError.checksum }
        return value
    }

    static func sha256(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func asset(_ asset: GitHubUpdate.Asset, update: GitHubUpdate, into directory: URL,
                              progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let file = directory.appendingPathComponent(asset.name)
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: file) } }
        if update.requiresAuthentication {
            guard let gh = ProcessRunner.locate("gh", home: FileManager.default.homeDirectoryForCurrentUser) else {
                throw GitHubUpdate.CheckError.accessRequired
            }
            FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            let code = try await UpdateProcess.run(gh,
                ["api", "--hostname", "github.com", "repos/\(GitHubUpdate.repository)/releases/assets/\(asset.id)",
                 "-H", "Accept: application/octet-stream"], output: handle, timeout: 900) {
                    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    progress(min(1, Double(size) / Double(asset.size)))
                }
            guard code == 0 else { throw UpdateError.download }
        } else {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(GitHubUpdate.repository)/releases/assets/\(asset.id)")!)
            request.timeoutInterval = 900
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("TokPulse", forHTTPHeaderField: "User-Agent")
            let delegate = DownloadObserver(expected: asset.size, progress: progress)
            let (temporary, response) = try await URLSession.shared.download(for: request, delegate: delegate)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.download }
            try FileManager.default.moveItem(at: temporary, to: file)
        }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard Int64(size ?? 0) == asset.size else { throw UpdateError.download }
        completed = true
        return file
    }
}

private final class DownloadObserver: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let expected: Int64
    let progress: @Sendable (Double) -> Void
    init(expected: Int64, progress: @escaping @Sendable (Double) -> Void) { self.expected = expected; self.progress = progress }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        progress(min(1, Double(totalBytesWritten) / Double(expected)))
    }
}

/// Bounded, cancellable process runner for update-only operations. Large downloads stream
/// straight to disk rather than being held in memory or printed to diagnostics.
enum UpdateProcess {
    static func run(_ executable: String, _ arguments: [String], output: FileHandle = .nullDevice,
                    timeout: TimeInterval = 120, tick: () -> Void = {}) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable); process.arguments = arguments
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        var environment = ProcessInfo.processInfo.environment
        environment["GH_PROMPT_DISABLED"] = "1"
        process.environment = environment
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            try Task.checkCancellation()
            guard Date() < deadline else { throw UpdateError.timeout }
            tick()
            try await Task.sleep(for: .milliseconds(200))
        }
        return process.terminationStatus
    }
}
