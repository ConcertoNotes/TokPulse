// tokpulse-statusline — Claude Code status line helper.
//
// Installed (only after explicit user consent) as the `statusLine.command` of a Claude Code
// config directory. Every time Claude Code refreshes its status line it pipes the session
// JSON to us. We:
//   1. keep ONLY whitelisted fields (rate_limits.<window>.used_percentage / resets_at,
//      a gateway spend-limit marker, auth-related env var *presence* and a masked base-URL
//      host) and write them atomically to ~/Library/Application Support/TOKPULSE/statusline/;
//   2. forward the untouched stdin to the user's ORIGINAL status line command (if any) and
//      pass its stdout/exit code through, so the user's status line keeps working.
// Nothing here ever reads, stores or prints credentials or conversation content.
// Foundation only, no dependencies, so it starts in a few milliseconds.

import Foundation
import CryptoKit

let schema = "tokpulse.statusline/1"

func argValue(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

let home = FileManager.default.homeDirectoryForCurrentUser
let appSupport = argValue("--app-support").map { URL(fileURLWithPath: $0) }
    ?? home.appendingPathComponent("Library/Application Support/TOKPULSE", isDirectory: true)
let env = ProcessInfo.processInfo.environment

let input = FileHandle.standardInput.readDataToEndOfFile()

// Which config directory is this session using? Env wins (it is what Claude Code itself uses),
// then the directory we were installed for.
let configDir: String = {
    if let d = env["CLAUDE_CONFIG_DIR"], !d.isEmpty { return (d as NSString).expandingTildeInPath }
    if let d = argValue("--config-dir") { return d }
    return home.appendingPathComponent(".claude").path
}()

func maskedHost(_ raw: String?) -> String? {
    guard let raw, !raw.isEmpty else { return nil }
    let s = raw.contains("://") ? raw : "https://\(raw)"
    guard let h = URLComponents(string: s)?.host?.lowercased(), !h.isEmpty else { return nil }
    let p = h.split(separator: ".")
    if p.count == 4, p.allSatisfy({ Int($0) != nil }) { return "\(p[0]).\(p[1]).*.*" }
    return h
}

func truthy(_ v: String?) -> Bool {
    guard let v = v?.lowercased(), !v.isEmpty else { return false }
    return !["0", "false", "no", "off"].contains(v)
}

func present(_ k: String) -> Bool { !(env[k] ?? "").isEmpty }

func capture() {
    guard let obj = try? JSONSerialization.jsonObject(with: input) as? [String: Any] else { return }
    var out: [String: Any] = [
        "schema": schema,
        "capturedAt": Int(Date().timeIntervalSince1970),
        "configDir": configDir,
        "env": [
            "useBedrock": truthy(env["CLAUDE_CODE_USE_BEDROCK"]),
            "useVertex": truthy(env["CLAUDE_CODE_USE_VERTEX"]),
            "useFoundry": truthy(env["CLAUDE_CODE_USE_FOUNDRY"]),
            "apiKey": present("ANTHROPIC_API_KEY"),
            "authToken": present("ANTHROPIC_AUTH_TOKEN"),
            "oauthTokenEnv": present("CLAUDE_CODE_OAUTH_TOKEN"),
            "baseUrlHost": maskedHost(env["ANTHROPIC_BASE_URL"]) as Any,
        ] as [String: Any],
    ]
    let sid = (obj["session_id"] as? String) ?? "unknown"
    let digest = SHA256.hash(data: Data(sid.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    out["session"] = digest
    if let v = obj["version"] as? String { out["version"] = v }

    var windows: [String: Any] = [:]
    var gateway = false
    if let rl = obj["rate_limits"] as? [String: Any] {
        for (key, value) in rl {
            guard let w = value as? [String: Any] else { continue }
            if key == "spend_limit" { gateway = true; continue } // never treated as subscription quota
            guard let used = (w["used_percentage"] as? NSNumber)?.doubleValue else { continue }
            var entry: [String: Any] = ["usedPercentage": used]
            if let r = (w["resets_at"] as? NSNumber)?.doubleValue { entry["resetsAt"] = r }
            else if let r = w["resets_at"] as? String { entry["resetsAt"] = r }
            windows[key] = entry
        }
    }
    out["rateLimits"] = windows
    out["gatewaySpendLimit"] = gateway

    let dir = appSupport.appendingPathComponent("statusline", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return }
    let dest = dir.appendingPathComponent("\(digest).json")
    let tmp = dir.appendingPathComponent(".\(digest).\(getpid()).tmp")
    FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
    if rename(tmp.path, dest.path) != 0 { unlink(tmp.path) }
}

/// Original status line command saved by the installer for this config directory.
func chainedCommand() -> String? {
    let f = appSupport.appendingPathComponent("statusline-chain.json")
    guard let d = try? Data(contentsOf: f),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let chains = o["chains"] as? [String: Any] else { return nil }
    let key = argValue("--config-dir") ?? configDir
    guard let entry = chains[key] as? [String: Any], let orig = entry["original"] as? [String: Any],
          let cmd = orig["command"] as? String, !cmd.isEmpty else { return nil }
    return cmd
}

capture()

guard let cmd = chainedCommand() else { exit(0) }

let p = Process()
p.executableURL = URL(fileURLWithPath: "/bin/sh")
p.arguments = ["-c", cmd]
let stdinPipe = Pipe()
p.standardInput = stdinPipe
p.standardOutput = FileHandle.standardOutput
p.standardError = FileHandle.standardError

// Claude Code cancels an in-flight status line script when a newer update arrives; make sure
// the chained command is cancelled with us.
signal(SIGTERM, SIG_IGN)
let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
term.setEventHandler { if p.isRunning { p.terminate() }; exit(143) }
term.resume()

do {
    try p.run()
    stdinPipe.fileHandleForWriting.write(input)
    try? stdinPipe.fileHandleForWriting.close()
    p.waitUntilExit()
    exit(p.terminationStatus)
} catch {
    exit(0)
}
