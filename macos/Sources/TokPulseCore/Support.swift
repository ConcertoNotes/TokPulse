import Foundation
import CryptoKit

// MARK: - Redaction

public enum Redact {
    /// "alice.smith@gmail.com" -> "a***h@gmail.com"
    public static func email(_ raw: String?) -> String? {
        guard let raw, let at = raw.firstIndex(of: "@") else { return nil }
        let local = raw[..<at], domain = raw[raw.index(after: at)...]
        guard let first = local.first else { return nil }
        let last = local.count > 2 ? String(local.last!) : ""
        return "\(first)***\(last)@\(domain)"
    }

    /// Host only, never path/query/userinfo. IPv4 is partially masked.
    public static func host(fromURL raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let withScheme = raw.contains("://") ? raw : "https://\(raw)"
        guard let comps = URLComponents(string: withScheme), let host = comps.host, !host.isEmpty else { return nil }
        return maskHost(host)
    }

    public static func maskHost(_ host: String) -> String {
        let parts = host.split(separator: ".")
        if parts.count == 4, parts.allSatisfy({ Int($0) != nil }) {
            return "\(parts[0]).\(parts[1]).*.*"
        }
        return host.lowercased()
    }

    public static func hash(_ s: String) -> String {
        let d = SHA256.hash(data: Data(s.utf8))
        return d.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Converts "claude_pro" / "claude_max_5x" / "pro" into a display label. We only
    /// prettify what the client reported; we never map plans to quota sizes.
    public static func planLabel(_ raw: String?) -> String? {
        guard var s = raw?.lowercased(), !s.isEmpty else { return nil }
        for p in ["claude_", "chatgpt_"] where s.hasPrefix(p) { s.removeFirst(p.count) }
        return s.split(separator: "_").map { w in
            w.allSatisfy(\.isNumber) || w.hasSuffix("x") && w.dropLast().allSatisfy(\.isNumber)
                ? String(w) : w.prefix(1).uppercased() + w.dropFirst()
        }.joined(separator: " ")
    }
}

// MARK: - Paths

public struct TokPulsePaths: Sendable {
    public var home: URL
    public var appSupport: URL

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser, appSupport: URL? = nil) {
        self.home = home
        self.appSupport = appSupport ?? home.appendingPathComponent("Library/Application Support/TOKPULSE", isDirectory: true)
    }

    public var statusLineDir: URL { appSupport.appendingPathComponent("statusline", isDirectory: true) }
    public var statusLineChainFile: URL { appSupport.appendingPathComponent("statusline-chain.json") }
    public var backupsDir: URL { appSupport.appendingPathComponent("backups", isDirectory: true) }
    public var databaseFile: URL { appSupport.appendingPathComponent("usage.sqlite") }
    public var quotaCacheFile: URL { appSupport.appendingPathComponent("quota-cache.json") }
    public var settingsFile: URL { appSupport.appendingPathComponent("settings.json") }

    public var defaultClaudeConfigDir: URL { home.appendingPathComponent(".claude", isDirectory: true) }
    public var claudeDesktopDir: URL { home.appendingPathComponent("Library/Application Support/Claude", isDirectory: true) }
    public var defaultCodexHome: URL { home.appendingPathComponent(".codex", isDirectory: true) }

    /// Global Claude Code state file for a config dir: ~/.claude.json for the default
    /// directory, <dir>/.claude.json when CLAUDE_CONFIG_DIR points elsewhere.
    public func claudeGlobalState(for configDir: URL) -> URL {
        if configDir.standardizedFileURL.path == defaultClaudeConfigDir.standardizedFileURL.path {
            return home.appendingPathComponent(".claude.json")
        }
        return configDir.appendingPathComponent(".claude.json")
    }

    public static let managedClaudeSettings = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")

    public func ensureDirectories() {
        for d in [appSupport, statusLineDir, backupsDir] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
    }
}

// MARK: - JSON helpers

public enum JSON {
    public static func object(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    public static func writeAtomically(_ object: Any, to url: URL, mode: Int = 0o600) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys])
        try writeAtomically(data, to: url, mode: mode)
    }

    public static func writeAtomically(_ data: Data, to url: URL, mode: Int = 0o600) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: tmp)
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: tmp.path)
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }
}

extension Dictionary where Key == String, Value == Any {
    func str(_ k: String) -> String? {
        if let s = self[k] as? String, !s.isEmpty { return s }
        return nil
    }
    func dict(_ k: String) -> [String: Any]? { self[k] as? [String: Any] }
    func num(_ k: String) -> Double? {
        if let n = self[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
        if let s = self[k] as? String { return Double(s) }
        return nil
    }
    func bool(_ k: String) -> Bool? {
        if let n = self[k] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        if let s = self[k] as? String { return ["1", "true", "yes"].contains(s.lowercased()) }
        if let n = self[k] as? NSNumber { return n.boolValue }
        return nil
    }
}

// MARK: - Dates

public enum DateParse {
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let isoNoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()

    public static func iso8601(_ s: String?) -> Date? {
        guard let s else { return nil }
        return iso.date(from: s) ?? isoNoFrac.date(from: s)
    }

    /// Accepts epoch seconds, epoch millis, or ISO strings.
    public static func flexible(_ v: Any?) -> Date? {
        if let s = v as? String { return iso8601(s) ?? Double(s).flatMap { epoch($0) } }
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return epoch(n.doubleValue) }
        return nil
    }

    public static func epoch(_ d: Double) -> Date? {
        let seconds = d > 1e11 ? d / 1000 : d
        guard seconds.isFinite, seconds > 0, seconds < 253_402_300_800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

public enum EnvTruthy {
    public static func isTrue(_ v: String?) -> Bool {
        guard let v = v?.trimmingCharacters(in: .whitespaces).lowercased(), !v.isEmpty else { return false }
        return !["0", "false", "no", "off"].contains(v)
    }
}
