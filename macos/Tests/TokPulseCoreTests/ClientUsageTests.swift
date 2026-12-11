import Foundation
import SQLite3
import XCTest
@testable import TokPulseCore

final class ClientUsageTests: XCTestCase {
    func testExternalHistoriesAndCursorImportAreIdempotent() throws {
        struct Fixture: Decodable {
            let files: [String: String]
            let databases: [String: [String]]
            let cursorCsv: String
            let expected: [String: Int64]
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fixture = try JSONDecoder().decode(Fixture.self,
            from: Data(contentsOf: root.appendingPathComponent("protocol/fixtures/client-usage.json")))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        func prepare(_ path: String) throws -> URL {
            let url = home.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return url
        }
        for (path, text) in fixture.files { try Data(text.utf8).write(to: prepare(path)) }
        for (path, sql) in fixture.databases {
            let url = try prepare(path)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, sql.joined(separator: "\n"), nil, nil, nil), SQLITE_OK)
        }
        let csv = try prepare("cursor.csv")
        try Data(fixture.cursorCsv.utf8).write(to: csv)

        let store = try UsageStore(inMemory: ())
        let ingestor = ClientUsageIngestor(store: store, pricing: .bundled, home: home, environment: [:])
        XCTAssertEqual(ingestor.scan(), 9)
        XCTAssertEqual(try ingestor.importCursor(csv), 2)
        XCTAssertEqual(ingestor.scan(), 0)
        XCTAssertEqual(try ingestor.importCursor(csv), 0)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .gmt
        let now = try XCTUnwrap(DateParse.iso8601("2026-12-11T12:00:00Z"))
        let query = UsageQuery(store: store, pricing: .bundled, calendar: cal)
        for (key, count) in fixture.expected {
            let family = try XCTUnwrap(ProviderFamily(rawValue: key))
            XCTAssertEqual(query.summary(family: family, now: now).today.total, count, key)
        }
        let total = fixture.expected.values.reduce(0, +)
        XCTAssertEqual(query.todayTokens(now: now), total)
        XCTAssertEqual(query.recentActivity(family: nil, now: now).last?.tokens.total, total)

        let invalid = try prepare("invalid.csv")
        try Data("Date,Model,Cost\n2026-12-11T08:30:00Z,example,1\n".utf8).write(to: invalid)
        XCTAssertThrowsError(try ingestor.importCursor(invalid))
        XCTAssertEqual(query.todayTokens(now: now), total)

        let realtimeLog = try prepare(".copilot/session-state/session/events.jsonl")
        let writer = try FileHandle(forWritingTo: realtimeLog)
        defer { try? writer.close() }
        _ = try writer.seekToEnd()
        try writer.write(contentsOf: Data(#"{"id":"new-call","type":"session.usage_record","timestamp":"2026-12-11T09:30:00Z","data":{"usage":{"inputTokens":10,"outputTokens":2}}}"#.utf8))
        XCTAssertEqual(ingestor.scan(), 0)
        try writer.write(contentsOf: Data([10]))
        XCTAssertEqual(ingestor.scan(), 1)
        XCTAssertEqual(query.todayTokens(now: now), total + 12)
    }
}
