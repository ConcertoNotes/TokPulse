import Foundation

/// Reads checkout-independent client histories and stores only normalized usage fields.
public final class ClientUsageIngestor: @unchecked Sendable {
    private let store: UsageStore
    private let pricing: PricingTable
    private let home: URL
    private let environment: [String: String]
    private let fm = FileManager.default

    private struct Input {
        let family: ProviderFamily
        let url: URL
        var session = ""
    }

    public init(store: UsageStore, pricing: PricingTable, home: URL, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.store = store
        self.pricing = pricing
        self.home = home
        self.environment = environment
    }

    private func directory(_ variable: String, default fallback: URL) -> URL {
        guard let value = environment[variable], value.hasPrefix("/") else { return fallback }
        return URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL
    }

    private var geminiRoots: [URL] {
        let base = directory("GEMINI_CLI_HOME", default: home)
        return [base.appendingPathComponent(".gemini/tmp"), base.appendingPathComponent(".cache/.gemini/tmp")]
    }
    private var kimiRoot: URL { directory("KIMI_CODE_HOME", default: home.appendingPathComponent(".kimi-code")).appendingPathComponent("sessions") }
    private var copilotRoot: URL { directory("COPILOT_HOME", default: home.appendingPathComponent(".copilot")).appendingPathComponent("session-state") }
    private var antigravityRoots: [URL] {
        ["antigravity", "antigravity-cli", "antigravity-ide"].map { home.appendingPathComponent(".gemini/\($0)/brain") }
    }
    private var dataHome: URL { directory("XDG_DATA_HOME", default: home.appendingPathComponent(".local/share")) }
    private var openCodeRoot: URL { dataHome.appendingPathComponent("opencode") }
    private var openCodeDB: URL {
        if let path = environment["OPENCODE_DB"], path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return openCodeRoot.appendingPathComponent("opencode.db")
    }
    private var devinRoot: URL { directory("DEVIN_SESSIONS_DIR", default: dataHome.appendingPathComponent("devin")) }
    private var dshRoots: [URL] {
        let standard = home.appendingPathComponent(".dsh")
        return Array(Set([standard, directory("DSH_HOME", default: standard)].map { $0.appendingPathComponent("sessions") }))
    }

    private lazy var historyDirectories: [URL] = {
        Array(Set(geminiRoots + [kimiRoot, copilotRoot, openCodeRoot, devinRoot]
                  + dshRoots + antigravityRoots))
    }()

    var watchDirectories: [URL] { historyDirectories.filter(directoryExists) }

    func changedHistory(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        if path == openCodeDB.path || path == openCodeDB.path + "-wal" { return true }
        guard name.hasSuffix(".jsonl") || name.hasSuffix(".zstd") || name.hasSuffix(".zst") || name.hasSuffix(".json") || name.hasSuffix(".db-wal")
                || name.hasSuffix(".db") else { return false }
        return historyDirectories.contains { path.hasPrefix($0.path + "/") }
    }

    @discardableResult
    public func scan() -> Int {
        inputs().reduce(0) { accepted, input in
            accepted + autoreleasepool { ingest(input) }
        }
    }

    @discardableResult
    public func importCursor(_ url: URL) throws -> Int {
        let events = try CursorUsageCSV.read(url).compactMap { $0.event(.cursor, pricing: pricing) }
        guard !events.isEmpty else { throw CursorUsageImportError.noUsage }
        return try store.commit(events: events, file: nil)
    }

    private func inputs() -> [Input] {
        var inputs: [Input] = []
        func add(_ family: ProviderFamily, _ url: URL, _ session: String = "") {
            inputs.append(Input(family: family, url: url, session: session))
        }

        for root in geminiRoots {
            for project in directories(root) {
                let chats = project.appendingPathComponent("chats")
                for url in children(chats) where url.lastPathComponent.hasPrefix("session-") && ["json", "jsonl"].contains(url.pathExtension) {
                    add(.gemini, url)
                }
                for session in directories(chats) {
                    for url in children(session) where url.pathExtension == "jsonl" { add(.gemini, url) }
                }
            }
        }
        for workspace in directories(kimiRoot) {
            for session in directories(workspace) {
                let agents = directories(session.appendingPathComponent("agents"))
                for agent in agents {
                    add(.kimi, agent.appendingPathComponent("wire.jsonl"), session.lastPathComponent)
                }
                if !agents.contains(where: { $0.lastPathComponent == "main" }) {
                    add(.kimi, session.appendingPathComponent("wire.jsonl"), session.lastPathComponent)
                }
            }
        }
        for session in directories(copilotRoot) { add(.copilot, session.appendingPathComponent("events.jsonl")) }
        for root in antigravityRoots {
            for session in directories(root) {
                let logs = session.appendingPathComponent(".system_generated/logs")
                add(.antigravity, logs.appendingPathComponent("transcript_full.jsonl"), session.lastPathComponent)
                for chunk in children(logs.appendingPathComponent("chunks/transcript_full")) where chunk.pathExtension == "jsonl" {
                    add(.antigravity, chunk, session.lastPathComponent)
                }
            }
        }

        add(.openCode, openCodeDB)
        for folder in directories(openCodeRoot.appendingPathComponent("storage/message")) {
            for url in children(folder) where url.pathExtension == "json" { add(.openCode, url) }
        }

        // Desktop's Devin Local and the CLI can share this store. Request IDs deduplicate mirrors.
        for base in [devinRoot.appendingPathComponent("cli"), devinRoot] {
            add(.devin, base.appendingPathComponent("sessions.db"))
            for session in directories(base.appendingPathComponent("sessions")) {
                add(.devin, session.appendingPathComponent("log.jsonl"), session.lastPathComponent)
            }
        }
        for root in dshRoots {
            for shard in directories(root) {
                for session in directories(shard) {
                    for url in children(session) where ["zstd", "zst", "jsonl"].contains(url.pathExtension) { add(.dsh, url) }
                }
            }
        }
        return inputs
    }

    private func children(_ url: URL) -> [URL] {
        (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                     options: [.skipsHiddenFiles])) ?? []
    }
    private func directories(_ url: URL) -> [URL] { children(url).filter(directoryExists) }
    private func directoryExists(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    private func identity(_ url: URL) -> (inode: Int64, size: Int64, stamp: String)? {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return (Int64(st.st_ino), st.st_size, "\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec):\(st.st_size)")
    }

    private func ingest(_ input: Input) -> Int {
        let url = input.url
        guard let id = identity(url) else { return 0 }
        let previous = store.fileRecord(url.path).flatMap { $0.family == input.family && $0.inode == id.inode ? $0 : nil }
        let database = url.pathExtension == "db" || input.family == .openCode && url == openCodeDB
        let stamp = database ? id.stamp + ":" + (identity(URL(fileURLWithPath: url.path + "-wal"))?.stamp ?? "") : id.stamp
        let jsonl = url.pathExtension == "jsonl"
        if previous?.state == stamp && (!jsonl || previous?.offset == id.size) { return 0 }

        var events: [UsageStore.Event] = []
        func collect(_ record: ClientUsageRecord?) {
            if let event = record?.event(input.family, pricing: pricing) { events.append(event) }
        }
        var offset = id.size
        if database {
            guard let result = ClientUsageSQLite.read(url, family: input.family, after: previous?.offset ?? 0, collect: collect) else { return 0 }
            offset = result
        } else if input.family == .dsh {
            var journal = DshUsageJournal()
            if jsonl {
                offset = JSONLTailReader.read(url: url, from: 0, prefilters: []) { bytes in
                    guard bytes.count <= 8 * 1024 * 1024, let row = Self.object(bytes) else { return }
                    collect(journal.record(row))
                }
            } else {
                guard let body = DshArchive.read(url, home: home) else { return 0 }
                for line in body.split(separator: 10) {
                    guard line.count <= 8 * 1024 * 1024, let row = Self.object(Data(line)) else { continue }
                    collect(journal.record(row))
                }
            }
        } else if jsonl {
            let fallback = input.family == .devin ? devinModel(url.deletingLastPathComponent()) : nil
            let from = previous.flatMap { $0.offset < id.size ? $0.offset : nil } ?? 0
            offset = JSONLTailReader.read(url: url, from: from, prefilters: lineFilters(input.family)) { bytes in
                guard bytes.count <= 8 * 1024 * 1024, let row = Self.object(bytes) else { return }
                switch input.family {
                case .gemini: collect(ClientUsageRecord.gemini(row))
                case .kimi: collect(ClientUsageRecord.kimi(row, session: input.session))
                case .copilot: collect(ClientUsageRecord.copilot(row))
                case .antigravity: collect(ClientUsageRecord.antigravity(row, session: input.session))
                case .devin: collect(ClientUsageRecord.devin(row, session: input.session, fallbackModel: fallback))
                default: break
                }
            }
        } else {
            guard let data = readSnapshot(url, size: id.size), let row = Self.object(data) else { return 0 }
            if input.family == .gemini {
                guard let rows = row["messages"] as? [[String: Any]] else { return 0 }
                for row in rows { collect(ClientUsageRecord.gemini(row)) }
            } else {
                collect(ClientUsageRecord.openCode(row))
            }
        }
        let state = UsageStore.FileRecord(path: url.path, family: input.family, size: id.size, offset: offset, inode: id.inode, state: stamp)
        return (try? store.commit(events: events, file: state)) ?? 0
    }

    private func lineFilters(_ family: ProviderFamily) -> [[UInt8]] {
        let key: String
        switch family {
        case .gemini: key = "\"tokens\""
        case .kimi: key = "\"usage.record\""
        case .copilot: key = "\"session.usage_record\""
        case .antigravity: key = "\"PLANNER_RESPONSE\""
        default: key = "\"input_tokens\""
        }
        return [Array(key.utf8)]
    }

    private func readSnapshot(_ url: URL, size: Int64) -> Data? {
        let limit = 64 * 1024 * 1024
        guard size <= limit, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    private func devinModel(_ directory: URL) -> String? {
        let url = directory.appendingPathComponent("meta.json")
        guard let info = identity(url), info.size <= 65_536, let data = readSnapshot(url, size: info.size) else { return nil }
        return Self.object(data)?.str("model")
    }

    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
