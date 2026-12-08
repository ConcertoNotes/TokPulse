import Foundation

public struct GitHubUpdate: Sendable {
    public static let repository = "ConcertoNotes/TokPulse"
    public static let releasesPage = URL(string: "https://github.com/\(repository)/releases")!

    public let version: String
    public let downloadURL: URL
    public let package: Asset
    public let checksums: Asset
    public let requiresAuthentication: Bool

    public struct Asset: Decodable, Sendable {
        public let id: Int64
        public let name: String
        public let size: Int64
        public let state: String
    }

    public enum CheckError: LocalizedError {
        case unknownVersion, accessRequired, unavailable, missingInstaller

        public var errorDescription: String? {
            switch self {
            case .unknownVersion: return "无法识别当前版本或 GitHub 发布的版本号。"
            case .accessRequired: return "请安装 GitHub CLI 并运行 gh auth login，使用有权访问 \(GitHubUpdate.repository) 的账号。"
            case .unavailable: return "暂时无法读取 GitHub Releases，请稍后重试。"
            case .missingInstaller: return "新版暂时没有可下载的 Mac 安装包。"
            }
        }
    }

    public static func check(currentVersion: String) async throws -> GitHubUpdate? {
        guard versionParts(currentVersion) != nil else { throw CheckError.unknownVersion }
        let endpoint = "repos/\(repository)/releases/latest"
        var request = URLRequest(url: URL(string: "https://api.github.com/\(endpoint)")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("TokPulse/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200:
            return try update(in: data, after: currentVersion)
        case 404:
            // GitHub returns 404 for unauthenticated access to a private repository.
            let authorizedData = await Task.detached(priority: .utility) {
                let home = FileManager.default.homeDirectoryForCurrentUser
                guard let gh = ProcessRunner.locate("gh", home: home) else { return nil as Data? }
                var environment = ProcessInfo.processInfo.environment
                environment["GH_PROMPT_DISABLED"] = "1"
                let result = ProcessRunner.run(gh, ["api", "--hostname", "github.com", endpoint],
                                               env: environment, timeout: 12)
                return result?.status == 0 ? result?.stdout : nil
            }.value
            guard let authorizedData else { throw CheckError.accessRequired }
            return try update(in: authorizedData, after: currentVersion, requiresAuthentication: true)
        default:
            throw CheckError.unavailable
        }
    }

    static func update(in data: Data, after currentVersion: String, requiresAuthentication: Bool = false) throws -> GitHubUpdate? {
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease else { return nil }
        let tag = release.tag_name
        let version = String(tag.dropFirst())
        guard tag.hasPrefix("v"), let published = versionParts(version), let current = versionParts(currentVersion) else {
            throw CheckError.unknownVersion
        }
        guard current.lexicographicallyPrecedes(published) else { return nil }

        let name = "TOKPULSE-\(version)-macOS-universal.dmg"
        guard let package = release.assets.first(where: { $0.name == name && $0.state == "uploaded" && $0.id > 0 && $0.size > 0 }),
              let checksums = release.assets.first(where: { $0.name == "SHA256SUMS.txt" && $0.state == "uploaded" && $0.id > 0 && $0.size > 0 && $0.size < 65536 }) else {
            throw CheckError.missingInstaller
        }
        let url = releasesPage.appendingPathComponent("download").appendingPathComponent(tag).appendingPathComponent(name)
        return GitHubUpdate(version: version, downloadURL: url, package: package, checksums: checksums,
                            requiresAuthentication: requiresAuthentication)
    }

    private static func versionParts(_ version: String) -> [UInt32]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt32($0) }
        guard parts.count == 3, parts.map({ String($0) }).joined(separator: ".") == version else { return nil }
        return parts
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }
}
