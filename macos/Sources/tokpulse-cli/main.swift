// tokpulse-cli — diagnostics. Prints exactly what the panel would show, as JSON or text.
//   tokpulse-cli usage [--db PATH]        ingest logs incrementally and print today/month
//   tokpulse-cli snapshot [--db PATH]     full engine snapshot (auth + quota + usage) as JSON
//   tokpulse-cli statusline status|install|uninstall [--config-dir DIR]
import Foundation
import TokPulseCore

func arg(_ n: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: n), i + 1 < a.count else { return nil }
    return a[i + 1]
}

let paths = TokPulsePaths()
let cmd = CommandLine.arguments.dropFirst().first ?? "snapshot"
let dbURL = arg("--db").map { URL(fileURLWithPath: $0) } ?? paths.databaseFile

func printJSON<T: Encodable>(_ v: T) {
    let e = JSONEncoder()
    e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    e.dateEncodingStrategy = .iso8601
    if let d = try? e.encode(v), let s = String(data: d, encoding: .utf8) { print(s) }
}

switch cmd {
case "apply-update":
    guard let file = arg("--plan") else { exit(2) }
    let status = await MacUpdateInstaller.apply(planFile: URL(fileURLWithPath: file))
    exit(status)
case "usage":
    let store = try UsageStore(url: dbURL)
    let ingestor = UsageIngestor(store: store, pricing: .bundled)
    let roots = UsageIngestor.defaultRoots(paths: paths, claudeConfigDirs: [paths.defaultClaudeConfigDir], codexHome: paths.defaultCodexHome)
    let t0 = Date()
    let r = ingestor.scan(roots: roots)
    let extra = ClientUsageIngestor(store: store, pricing: .bundled, home: paths.home).scan()
    let dt = Date().timeIntervalSince(t0)
    FileHandle.standardError.write("ingested files=\(r.filesRead) events=\(r.eventsAccepted + extra) bytes=\(r.bytesRead) in \(String(format: "%.2f", dt))s\n".data(using: .utf8)!)
    let q = UsageQuery(store: store, pricing: .bundled)
    for fam in ProviderFamily.allCases {
        let s = q.summary(family: fam)
        print("== \(fam.rawValue) today: tokens=\(s.today.total) in=\(s.today.input) out=\(s.today.output) cw=\(s.today.cacheWrite) cr=\(s.today.cacheRead) cost=$\(String(format: "%.4f", s.todayCostUSD)) hit=\(s.today.cacheHitRate.map { String(format: "%.1f%%", $0 * 100) } ?? "-")")
        for m in s.todayByModel { print("   \(m.model): \(m.tokens.total) $\(String(format: "%.4f", m.costUSD))") }
        if !s.unpricedModels.isEmpty { print("   unpriced: \(s.unpricedModels)") }
        let b = q.billing(family: fam, month: q.currentMonth())
        print("   month \(b.month): $\(String(format: "%.2f", b.totalCostUSD)) avg/day $\(String(format: "%.2f", b.averageDailyCostUSD)) peak \(b.peakDay?.day ?? "-") $\(String(format: "%.2f", b.peakDay?.costUSD ?? 0))")
        for m in q.monthSummaries(family: fam) { print("   \(m.month): $\(String(format: "%.2f", m.costUSD)) tokens=\(m.tokens)") }
    }
    if let rl = ingestor.latestCodexRateLimits { printJSON(rl.windows) } else { print("codex rate_limits in logs: none (all null)") }
case "snapshot":
    let helper = arg("--helper") ?? Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("tokpulse-statusline").path
    let w = EngineWorker(paths: paths, helperPath: helper)
    let t0 = Date()
    let snap = w.bootstrap(dbURL: dbURL)
    FileHandle.standardError.write("snapshot in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s\n".data(using: .utf8)!)
    printJSON(snap)
case "statusline":
    let sub = CommandLine.arguments.dropFirst(2).first ?? "status"
    let dir = URL(fileURLWithPath: arg("--config-dir") ?? paths.defaultClaudeConfigDir.path)
    let helper = arg("--helper") ?? Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("tokpulse-statusline").path
    let appSupport = arg("--app-support").map { URL(fileURLWithPath: $0) }
    let inst = StatusLineInstaller(paths: TokPulsePaths(appSupport: appSupport), helperPath: helper)
    switch sub {
    case "install": try inst.install(configDir: dir); print("installed for \(dir.path)")
    case "uninstall": try inst.uninstall(configDir: dir); print("uninstalled for \(dir.path)")
    default: print("\(inst.state(configDir: dir))")
    }
default:
    FileHandle.standardError.write("unknown command\n".data(using: .utf8)!)
    exit(2)
}
