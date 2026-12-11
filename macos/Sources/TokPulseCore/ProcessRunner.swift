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
        public var userKey: String? = nil
        public var accountKey: String? = nil

        func matches(_ other: Self) -> Bool {
            type == other.type &&
            (userKey == nil || other.userKey == nil || userKey == other.userKey) &&
            (accountKey == nil || other.accountKey == nil || accountKey == other.accountKey)
        }
    }
    public struct Result: Sendable {
        public var account: Account?
        public var windows: [QuotaWindow]
        public var rateLimitError: String?
        public var planType: String?
        var quotaStatus: ClientQuotaReading.Status = .unavailable
        var ordinaryUsageAllowed: Bool?

        var quotaReading: ClientQuotaReading {
            .init(status: quotaStatus, windows: windows, plan: planType, observedAt: windows.map(\.observedAt).max(),
                  ordinaryUsageAllowed: ordinaryUsageAllowed)
        }
    }

    public static func query(executable: String, codexHome: URL?, includeRateLimits: Bool, timeout: TimeInterval = 8) -> Result? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = ["-s", "read-only", "-a", "never", "app-server"]
        var env = ProcessInfo.processInfo.environment
        if let codexHome { env["CODEX_HOME"] = codexHome.path }
        p.environment = env
        if let codexHome { p.currentDirectoryURL = codexHome.deletingLastPathComponent() }
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = FileHandle.nullDevice
        let writer = inPipe.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try p.run() } catch { return nil }
        defer {
            try? writer.close()
            if p.isRunning {
                p.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
                    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                }
            }
        }
        let deadline = DispatchTime.now() + timeout
        var buffer = Data()
        let reader = outPipe.fileHandleForReading.fileDescriptor

        func send(_ o: [String: Any]) {
            guard var d = try? JSONSerialization.data(withJSONObject: o) else { return }
            d.append(0x0A)
            try? writer.write(contentsOf: d)
        }
        func waitFor(id: Int) -> [String: Any]? {
            var chunk = [UInt8](repeating: 0, count: 8192)
            while DispatchTime.now() < deadline && buffer.count <= 2 * 1024 * 1024 {
                if let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if let o = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                       (o["id"] as? NSNumber)?.intValue == id { return o }
                    continue
                }
                let left = deadline.uptimeNanoseconds - min(deadline.uptimeNanoseconds, DispatchTime.now().uptimeNanoseconds)
                var fd = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
                let ready = poll(&fd, 1, Int32(min(UInt64(Int32.max), left / 1_000_000 + 1)))
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0 else { return nil }
                let count = read(reader, &chunk, chunk.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return nil }
                buffer.append(contentsOf: chunk.prefix(count))
            }
            return nil
        }

        send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "tokpulse", "version": "0.1"]]])
        guard waitFor(id: 1)?["result"] != nil else { return nil }
        send(["method": "initialized", "params": [:] as [String: Any]])
        send(["id": 2, "method": "account/read", "params": ["refreshToken": false]])
        var result = Result(account: nil, windows: [], rateLimitError: nil, planType: nil)
        guard let accountResponse = waitFor(id: 2)?.dict("result") else { return nil }
        if let a = accountResponse.dict("account") {
            result.account = Account(type: a.str("type"), maskedEmail: Redact.email(a.str("email")), planType: a.str("planType"),
                                     userKey: (accountResponse.str("userId") ?? a.str("email")).map(Redact.hash),
                                     accountKey: accountResponse.dict("workspaceRouting")?.str("chatgptAccountId").map(Redact.hash))
        } else if accountResponse["account"] is NSNull {
            result.quotaStatus = .signInRequired
        }
        if result.account?.type == "apiKey" { result.quotaStatus = .apiMode }
        guard includeRateLimits, result.account?.type == "chatgpt" else { return result }
        send(["id": 3, "method": "account/rateLimits/read", "params": [:] as [String: Any]])
        guard let response = waitFor(id: 3) else { return result }
        if let err = response.dict("error") {
            result.rateLimitError = err.str("message")
            if err.dict("data")?.str("reason") == "usageUnavailable" { result.quotaStatus = .noQuota }
        } else if let payload = response.dict("result") {
            if let key = payload.str("accountId").map(Redact.hash) {
                if let expected = result.account?.accountKey, expected != key { return result }
                result.account?.accountKey = key
            }
            let limits = rateLimits(payload, at: .now)
            result.windows = limits.windows
            result.planType = limits.plan
            result.ordinaryUsageAllowed = payload["ordinaryUsageAllowed"] as? Bool
            result.quotaStatus = limits.windows.isEmpty ? .noQuota : .available
        }
        return result
    }

    static func rateLimits(_ payload: [String: Any], at now: Date) -> (windows: [QuotaWindow], plan: String?) {
        let legacy = payload.dict("rateLimits") ?? payload.dict("rate_limits")
        var buckets = payload.dict("rateLimitsByLimitId") ?? payload.dict("rate_limits_by_limit_id") ?? [:]
        if let legacy {
            let id = legacy.str("limitId") ?? legacy.str("limit_id") ?? "codex"
            if buckets.dict(id) == nil { buckets[id] = legacy }
        }
        let ordered = (buckets["codex"] == nil ? [] : ["codex"]) + buckets.keys.filter { $0 != "codex" }.sorted()
        let windows = ordered.flatMap { id -> [QuotaWindow] in
            guard let bucket = buckets.dict(id) else { return [] }
            return quotaWindows(bucket, limitID: id, source: .codexAppServer, at: now)
        }
        let primary = buckets.dict("codex") ?? legacy
        return (windows, primary?.str("planType") ?? primary?.str("plan_type"))
    }

    static func quotaWindows(_ bucket: [String: Any], limitID: String, source: QuotaDataSource, at time: Date) -> [QuotaWindow] {
        let name = bucket.str("limitName") ?? bucket.str("limit_name") ?? limitID
        return ["primary", "secondary"].compactMap { key in
            guard let w = bucket.dict(key),
                  let used = w.num("usedPercent") ?? w.num("used_percent"), used.isFinite, (0...100).contains(used) else { return nil }
            let minutes = (w.num("windowDurationMins") ?? w.num("window_minutes")).flatMap(Int.init(exactly:)).flatMap { $0 > 0 ? $0 : nil }
            var reset = DateParse.flexible(w["resetsAt"] ?? w["resets_at"])
            if reset == nil, let secs = w.num("resets_in_seconds"), (0...Double(Int32.max)).contains(secs) { reset = time + secs }
            let period = minutes == nil ? (key == "primary" ? "主额度" : "第二额度") : QuotaLabels.forMinutes(minutes)
            return QuotaWindow(id: limitID == "codex" ? key : "\(limitID):\(key)",
                               label: limitID == "codex" ? period : "\(name) · \(period)",
                               usedPercent: used, resetsAt: reset, windowMinutes: minutes, observedAt: time, source: source)
        }
    }
}
