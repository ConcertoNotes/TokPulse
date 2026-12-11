import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Local statistics database. Stores ONLY hourly token aggregates per model, file read
/// offsets and 64-bit dedup hashes. No prompts, no message content, no credentials.
public final class UsageStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()
    public static let schemaVersion = 2

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw StoreError.open(String(cString: sqlite3_errmsg(db)))
        }
        try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-512; PRAGMA temp_store=MEMORY;")
        try migrate()
    }

    /// In-memory store for tests.
    public init(inMemory: Void = ()) throws {
        guard sqlite3_open(":memory:", &db) == SQLITE_OK else { throw StoreError.open("memory") }
        try migrate()
    }

    deinit { sqlite3_close(db) }

    public enum StoreError: Error { case open(String), sql(String) }

    private func migrate() throws {
        let v = (try? scalarInt("PRAGMA user_version")) ?? 0
        if v != Self.schemaVersion {
            try exec("""
            DROP TABLE IF EXISTS files; DROP TABLE IF EXISTS seen; DROP TABLE IF EXISTS markers; DROP TABLE IF EXISTS usage; DROP TABLE IF EXISTS meta;
            CREATE TABLE files(path TEXT PRIMARY KEY, family TEXT NOT NULL, size INTEGER NOT NULL, offset INTEGER NOT NULL,
                               inode INTEGER NOT NULL, state TEXT);
            CREATE TABLE seen(h INTEGER PRIMARY KEY, input INTEGER, output INTEGER, cw5m INTEGER, cw1h INTEGER, cr INTEGER) WITHOUT ROWID;
            CREATE TABLE markers(h INTEGER PRIMARY KEY) WITHOUT ROWID;
            CREATE TABLE usage(hour INTEGER NOT NULL, family TEXT NOT NULL, model TEXT NOT NULL, long INTEGER NOT NULL,
                               input INTEGER NOT NULL, output INTEGER NOT NULL, cw5m INTEGER NOT NULL, cw1h INTEGER NOT NULL,
                               cr INTEGER NOT NULL, reasoning INTEGER NOT NULL, requests INTEGER NOT NULL,
                               PRIMARY KEY(hour, family, model, long)) WITHOUT ROWID;
            CREATE TABLE meta(k TEXT PRIMARY KEY, v TEXT);
            PRAGMA user_version=\(Self.schemaVersion);
            """)
        }
        // Added later without a version bump so existing usage aggregates are kept (no re-index).
        try exec("""
        CREATE TABLE IF NOT EXISTS quota_samples(account TEXT NOT NULL, window TEXT NOT NULL, at INTEGER NOT NULL,
            used REAL NOT NULL, resets INTEGER, source TEXT NOT NULL, PRIMARY KEY(account, window, at)) WITHOUT ROWID;
        """)
    }

    // MARK: low level

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let m = err.map { String(cString: $0) } ?? "?"; sqlite3_free(err)
            throw StoreError.sql(m)
        }
    }

    private func scalarInt(_ sql: String) throws -> Int {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw StoreError.sql(sql) }
        defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
    }

    private func prepare(_ sql: String) -> OpaquePointer? {
        var st: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &st, nil)
        return st
    }

    // MARK: files

    public struct FileRecord: Sendable {
        public var path: String; public var family: ProviderFamily
        public var size: Int64; public var offset: Int64; public var inode: Int64; public var state: String?
    }

    public func fileRecord(_ path: String) -> FileRecord? {
        lock.lock(); defer { lock.unlock() }
        guard let st = prepare("SELECT family,size,offset,inode,state FROM files WHERE path=?") else { return nil }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, path, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(st) == SQLITE_ROW else { return nil }
        guard let fam = ProviderFamily(rawValue: String(cString: sqlite3_column_text(st, 0))) else { return nil }
        let state = sqlite3_column_text(st, 4).map { String(cString: $0) }
        return FileRecord(path: path, family: fam, size: sqlite3_column_int64(st, 1), offset: sqlite3_column_int64(st, 2),
                          inode: sqlite3_column_int64(st, 3), state: state)
    }

    // MARK: batch ingest

    public struct Event: Sendable {
        public var dedupHash: Int64?
        public var timestamp: Date
        public var family: ProviderFamily
        public var model: String
        public var longContext: Bool
        public var tokens: TokenCounts
        /// Record this marker (e.g. message id) when the event is accepted.
        public var messageMarker: Int64?
        /// Drop the event if `messageMarker` was already recorded (sidechain replays).
        public var dropIfMarkerSeen = false
        /// On a duplicate key, add only the positive field-wise difference (streaming lines
        /// of one response can carry growing usage; ccusage keeps the larger one).
        public var mergeLargerDuplicate = false
        public init(dedupHash: Int64?, timestamp: Date, family: ProviderFamily, model: String, longContext: Bool, tokens: TokenCounts) {
            self.dedupHash = dedupHash; self.timestamp = timestamp; self.family = family
            self.model = model; self.longContext = longContext; self.tokens = tokens
        }
    }

    /// Applies parsed events and the new file offset in ONE transaction, so a crash can
    /// never double count: either both the aggregates and the offset move, or neither.
    @discardableResult
    public func commit(events: [Event], file: FileRecord?) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        try exec("BEGIN IMMEDIATE")
        var accepted = 0
        do {
            let seenSt = prepare("INSERT OR IGNORE INTO seen(h,input,output,cw5m,cw1h,cr) VALUES(?,?,?,?,?,?)")
            let getSt = prepare("SELECT input,output,cw5m,cw1h,cr FROM seen WHERE h=?")
            let setSt = prepare("UPDATE seen SET input=?,output=?,cw5m=?,cw1h=?,cr=? WHERE h=?")
            let mkGet = prepare("SELECT 1 FROM markers WHERE h=?")
            let mkPut = prepare("INSERT OR IGNORE INTO markers(h) VALUES(?)")
            let upSt = prepare("""
            INSERT INTO usage(hour,family,model,long,input,output,cw5m,cw1h,cr,reasoning,requests) VALUES(?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(hour,family,model,long) DO UPDATE SET input=input+excluded.input, output=output+excluded.output,
              cw5m=cw5m+excluded.cw5m, cw1h=cw1h+excluded.cw1h, cr=cr+excluded.cr, reasoning=reasoning+excluded.reasoning,
              requests=requests+excluded.requests
            """)
            defer { [seenSt, upSt, getSt, setSt, mkGet, mkPut].forEach { sqlite3_finalize($0) } }
            for e in events {
                var t = e.tokens
                if e.dropIfMarkerSeen, let m = e.messageMarker {
                    sqlite3_reset(mkGet); sqlite3_bind_int64(mkGet, 1, m)
                    if sqlite3_step(mkGet) == SQLITE_ROW { continue }
                }
                if let h = e.dedupHash {
                    sqlite3_reset(seenSt); sqlite3_bind_int64(seenSt, 1, h)
                    for (i, v) in [t.input, t.output, t.cacheWrite5m, t.cacheWrite1h, t.cacheRead].enumerated() {
                        sqlite3_bind_int64(seenSt, Int32(2 + i), v)
                    }
                    guard sqlite3_step(seenSt) == SQLITE_DONE else { continue }
                    if sqlite3_changes(db) == 0 {
                        // Duplicate key.
                        guard e.mergeLargerDuplicate else { continue }
                        sqlite3_reset(getSt); sqlite3_bind_int64(getSt, 1, h)
                        guard sqlite3_step(getSt) == SQLITE_ROW else { continue }
                        let old = (0..<5).map { sqlite3_column_int64(getSt, Int32($0)) }
                        let new = [t.input, t.output, t.cacheWrite5m, t.cacheWrite1h, t.cacheRead]
                        let delta = zip(new, old).map { max(0, $0 - $1) }
                        if delta.allSatisfy({ $0 == 0 }) { continue }
                        sqlite3_reset(setSt)
                        for (i, v) in zip(new, old).map({ max($0, $1) }).enumerated() { sqlite3_bind_int64(setSt, Int32(1 + i), v) }
                        sqlite3_bind_int64(setSt, 6, h); sqlite3_step(setSt)
                        var d = TokenCounts()
                        d.input = delta[0]; d.output = delta[1]; d.cacheWrite5m = delta[2]; d.cacheWrite1h = delta[3]; d.cacheRead = delta[4]
                        t = d // requests stays 0: same request
                    }
                }
                if let m = e.messageMarker, !e.dropIfMarkerSeen {
                    sqlite3_reset(mkPut); sqlite3_bind_int64(mkPut, 1, m); sqlite3_step(mkPut)
                }
                let hour = Int64(e.timestamp.timeIntervalSince1970 / 3600) * 3600
                sqlite3_reset(upSt)
                sqlite3_bind_int64(upSt, 1, hour)
                sqlite3_bind_text(upSt, 2, e.family.rawValue, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(upSt, 3, e.model, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(upSt, 4, e.longContext ? 1 : 0)
                for (i, v) in [t.input, t.output, t.cacheWrite5m, t.cacheWrite1h, t.cacheRead, t.reasoning, t.requests].enumerated() {
                    sqlite3_bind_int64(upSt, Int32(5 + i), v)
                }
                if sqlite3_step(upSt) == SQLITE_DONE { accepted += 1 }
            }
            if let f = file {
                let st = prepare("INSERT OR REPLACE INTO files(path,family,size,offset,inode,state) VALUES(?,?,?,?,?,?)")
                defer { sqlite3_finalize(st) }
                sqlite3_bind_text(st, 1, f.path, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(st, 2, f.family.rawValue, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(st, 3, f.size); sqlite3_bind_int64(st, 4, f.offset); sqlite3_bind_int64(st, 5, f.inode)
                if let s = f.state { sqlite3_bind_text(st, 6, s, -1, SQLITE_TRANSIENT) } else { sqlite3_bind_null(st, 6) }
                sqlite3_step(st)
            }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK"); throw error
        }
        return accepted
    }

    // MARK: queries

    public struct Row: Sendable {
        public var hour: Int64; public var model: String; public var long: Bool; public var tokens: TokenCounts
    }

    public func rows(family: ProviderFamily?, from: Date, to: Date) -> [Row] {
        lock.lock(); defer { lock.unlock() }
        let familyFilter = family == nil ? "" : "AND family=?3"
        guard let st = prepare("""
        SELECT hour,model,long,input,output,cw5m,cw1h,cr,reasoning,requests FROM usage
        WHERE hour>=?1 AND hour<?2 \(familyFilter) ORDER BY hour
        """) else { return [] }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, Int64(from.timeIntervalSince1970 / 3600) * 3600)
        sqlite3_bind_int64(st, 2, Int64(to.timeIntervalSince1970))
        if let family { sqlite3_bind_text(st, 3, family.rawValue, -1, SQLITE_TRANSIENT) }
        var out: [Row] = []
        while sqlite3_step(st) == SQLITE_ROW {
            var t = TokenCounts()
            t.input = sqlite3_column_int64(st, 3); t.output = sqlite3_column_int64(st, 4)
            t.cacheWrite5m = sqlite3_column_int64(st, 5); t.cacheWrite1h = sqlite3_column_int64(st, 6)
            t.cacheRead = sqlite3_column_int64(st, 7); t.reasoning = sqlite3_column_int64(st, 8)
            t.requests = sqlite3_column_int64(st, 9)
            out.append(Row(hour: sqlite3_column_int64(st, 0), model: String(cString: sqlite3_column_text(st, 1)),
                           long: sqlite3_column_int64(st, 2) != 0, tokens: t))
        }
        return out
    }

    public func earliestHour(family: ProviderFamily) -> Date? {
        lock.lock(); defer { lock.unlock() }
        guard let st = prepare("SELECT MIN(hour) FROM usage WHERE family=?") else { return nil }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, family.rawValue, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(st) == SQLITE_ROW, sqlite3_column_type(st, 0) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(st, 0)))
    }

    public func meta(_ k: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let st = prepare("SELECT v FROM meta WHERE k=?") else { return nil }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, k, -1, SQLITE_TRANSIENT)
        return sqlite3_step(st) == SQLITE_ROW ? sqlite3_column_text(st, 0).map { String(cString: $0) } : nil
    }

    public func setMeta(_ k: String, _ v: String) {
        lock.lock(); defer { lock.unlock() }
        guard let st = prepare("INSERT OR REPLACE INTO meta(k,v) VALUES(?,?)") else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, k, -1, SQLITE_TRANSIENT); sqlite3_bind_text(st, 2, v, -1, SQLITE_TRANSIENT)
        sqlite3_step(st)
    }

    // MARK: quota history (percentages + timestamps only)

    private var lastQuotaPrune = Date.distantPast

    public struct QuotaSample: Sendable, Equatable {
        public var account: String; public var window: String; public var at: Date
        public var used: Double; public var resetsAt: Date?; public var source: String
        public init(account: String, window: String, at: Date, used: Double, resetsAt: Date?, source: String) {
            self.account = account; self.window = window; self.at = at; self.used = used; self.resetsAt = resetsAt; self.source = source
        }
    }

    /// Records observations (idempotent per account/window/second) and prunes anything older than 35 days.
    public func recordQuota(_ samples: [QuotaSample]) {
        guard !samples.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        guard (try? exec("BEGIN")) != nil else { return }
        if let st = prepare("INSERT OR IGNORE INTO quota_samples(account,window,at,used,resets,source) VALUES(?,?,?,?,?,?)") {
            for q in samples {
                sqlite3_reset(st)
                sqlite3_bind_text(st, 1, q.account, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(st, 2, q.window, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(st, 3, Int64(q.at.timeIntervalSince1970))
                sqlite3_bind_double(st, 4, q.used)
                if let r = q.resetsAt { sqlite3_bind_int64(st, 5, Int64(r.timeIntervalSince1970)) } else { sqlite3_bind_null(st, 5) }
                sqlite3_bind_text(st, 6, q.source, -1, SQLITE_TRANSIENT)
                sqlite3_step(st)
            }
            sqlite3_finalize(st)
        }
        if Date().timeIntervalSince(lastQuotaPrune) > 3600 {     // prune at most hourly
            lastQuotaPrune = Date()
            let cutoff = Int64(Date().timeIntervalSince1970) - 35 * 86400
            try? exec("DELETE FROM quota_samples WHERE at < \(cutoff)")
        }
        try? exec("COMMIT")
    }

    public func quotaHistory(account: String, window: String, since: Date) -> [QuotaSample] {
        lock.lock(); defer { lock.unlock() }
        guard let st = prepare("SELECT at,used,resets,source FROM quota_samples WHERE account=? AND window=? AND at>=? ORDER BY at") else { return [] }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, account, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(st, 2, window, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(st, 3, Int64(since.timeIntervalSince1970))
        var out: [QuotaSample] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let r = sqlite3_column_type(st, 2) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(st, 2)))
            out.append(QuotaSample(account: account, window: window, at: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(st, 0))),
                                   used: sqlite3_column_double(st, 1), resetsAt: r, source: String(cString: sqlite3_column_text(st, 3))))
        }
        return out
    }

    /// Releases SQLite page cache (called when the panel closes).
    public func shrinkMemory() {
        lock.lock(); defer { lock.unlock() }
        sqlite3_db_release_memory(db)
    }
}
