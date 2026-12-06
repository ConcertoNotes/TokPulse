import Foundation

/// Runs short-lived official CLI commands (`claude auth status`, `codex app-server`) on demand.
/// Never used on a timer; callers throttle. Output is parsed in memory and discarded.
public enum ProcessRunner {
    public struct Output: Sendable { public var status: Int32; public var stdout: Data }

    public static func run(_ executable: String, _ args: [String], env: [String: String]? = nil,
                           cwd: URL? = nil, timeout: TimeInterval = 5) -> Output? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        if let env { p.environment = env }
        p.currentDirectoryURL = cwd ?? FileManager.default.homeDirectoryForCurrentUser
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        // Collect stdout incrementally and stop at process exit: CLIs may leave a background child
        // holding the pipe open, so we must not wait for EOF.
        let lock = NSLock()
        var data = Data()
        out.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            lock.lock(); data.append(chunk); lock.unlock()
        }
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { out.fileHandleForReading.readabilityHandler = nil; return nil }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            out.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        Thread.sleep(forTimeInterval: 0.05)
        out.fileHandleForReading.readabilityHandler = nil
        let rest = (try? out.fileHandleForReading.readToEnd()) ?? nil
        lock.lock(); if let rest { data.append(rest) }; let result = data; lock.unlock()
        return Output(status: p.terminationStatus, stdout: result)
    }

    /// Locates an executable without spawning a login shell.
    public static func locate(_ name: String, home: URL, extra: [String] = []) -> String? {
        var candidates = extra
        let h = home.path
        candidates += ["\(h)/.local/bin/\(name)", "\(h)/.claude/local/\(name)", "/opt/homebrew/bin/\(name)",
                       "/usr/local/bin/\(name)", "\(h)/.npm-global/bin/\(name)", "\(h)/.bun/bin/\(name)",
                       "\(h)/.volta/bin/\(name)", "\(h)/.local/share/pnpm/\(name)", "\(h)/Library/pnpm/\(name)",
                       "/Applications/Codex.app/Contents/Resources/\(name)"]
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            candidates.append("\(dir)/\(name)")
        }
        // fnm / nvm managed node globals
        for base in ["\(h)/.local/state/fnm_multishells", "\(h)/.nvm/versions/node", "\(h)/.local/share/fnm/node-versions"] {
            if let items = try? FileManager.default.contentsOfDirectory(atPath: base) {
                for i in items.sorted().reversed() {
                    candidates.append("\(base)/\(i)/bin/\(name)")
                    candidates.append("\(base)/\(i)/installation/bin/\(name)")
                }
            }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

/// Minimal line-delimited JSON-RPC client for `codex app-server` (official Codex interface used
/// by IDE integrations). Started on demand, closed immediately after the reads.
public enum CodexAppServer {
    public struct Account: Sendable, Equatable {
        public var type: String?       // "chatgpt" | "apiKey"
        public var maskedEmail: String?
        public var planType: String?
    }
    public struct Result: Sendable {
        public var account: Account?
        public var windows: [QuotaWindow]
        public var rateLimitError: String?
        public var planType: String?
    }

    public static func query(executable: String, codexHome: URL?, includeRateLimits: Bool, timeout: TimeInterval = 8) -> Result? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = ["-s", "read-only", "-a", "never", "app-server"]
        var env = ProcessInfo.processInfo.environment
        if let codexHome { env["CODEX_HOME"] = codexHome.path }
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        defer {
            try? inPipe.fileHandleForWriting.close()
            if p.isRunning { p.terminate() }
        }
        let deadline = Date().addingTimeInterval(timeout)
        // Watchdog: a hung server is killed, which closes the pipe and unblocks the reader.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak p] in
            if let p, p.isRunning { p.terminate() }
        }
        var buffer = Data()
        let reader = outPipe.fileHandleForReading

        func send(_ o: [String: Any]) {
            guard var d = try? JSONSerialization.data(withJSONObject: o) else { return }
            d.append(0x0A)
            inPipe.fileHandleForWriting.write(d)
        }
        func waitFor(id: Int) -> [String: Any]? {
            while Date() < deadline {
                if let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                       (o["id"] as? NSNumber)?.intValue == id { return o }
                    continue
                }
                let chunk = reader.availableData
                if chunk.isEmpty { return nil }
                buffer.append(chunk)
            }
            return nil
        }

        send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "tokpulse", "version": "0.1"]]])
        guard waitFor(id: 1)?["result"] != nil else { return nil }
        send(["method": "initialized", "params": [:] as [String: Any]])
        send(["id": 2, "method": "account/read", "params": [:] as [String: Any]])
        var result = Result(account: nil, windows: [], rateLimitError: nil, planType: nil)
        if let r = waitFor(id: 2)?["result"] as? [String: Any], let a = r["account"] as? [String: Any] {
            result.account = Account(type: a.str("type"), maskedEmail: Redact.email(a.str("email")), planType: a.str("planType"))
        }
        if includeRateLimits {
            send(["id": 3, "method": "account/rateLimits/read", "params": [:] as [String: Any]])
            if let resp = waitFor(id: 3) {
                if let err = resp["error"] as? [String: Any] {
                    result.rateLimitError = err.str("message")
                } else if let r = resp["result"] as? [String: Any] {
                    let rl = r.dict("rateLimits") ?? r.dict("rate_limits") ?? [:]
                    let now = Date()
                    for key in ["primary", "secondary"] {
                        guard let w = rl.dict(key), let used = w.num("usedPercent") ?? w.num("used_percent") else { continue }
                        let mins = (w.num("windowDurationMins") ?? w.num("window_minutes")).map { Int($0) }
                        windows(&result.windows, key, used, mins, DateParse.flexible(w["resetsAt"] ?? w["resets_at"]), now)
                    }
                    result.planType = rl.str("planType") ?? rl.str("plan_type")
                }
            }
        }
        return result
    }

    private static func windows(_ arr: inout [QuotaWindow], _ id: String, _ used: Double, _ mins: Int?, _ reset: Date?, _ now: Date) {
        arr.append(QuotaWindow(id: id, label: QuotaLabels.forMinutes(mins), usedPercent: used, resetsAt: reset,
                               windowMinutes: mins, observedAt: now, source: .codexAppServer))
    }
}
