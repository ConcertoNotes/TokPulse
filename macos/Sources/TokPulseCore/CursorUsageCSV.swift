import Foundation

public enum CursorUsageImportError: LocalizedError {
    case unreadable, invalidColumns, noUsage

    public var errorDescription: String? {
        switch self {
        case .unreadable: return "无法读取此 CSV 文件"
        case .invalidColumns: return "请选择含日期、模型及 Token 明细的 Cursor 用量 CSV"
        case .noUsage: return "CSV 中没有可导入的 Cursor Token 记录"
        }
    }
}

enum CursorUsageCSV {
    static func read(_ url: URL) throws -> [ClientUsageRecord] {
        let limit = 64 * 1024 * 1024
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw CursorUsageImportError.unreadable }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              let text = String(data: data, encoding: .utf8) else { throw CursorUsageImportError.unreadable }
        return try parse(text)
    }

    static func parse(_ text: String) throws -> [ClientUsageRecord] {
        var rows = CSVRows(text)
        guard let header = rows.next() else { throw CursorUsageImportError.invalidColumns }

        let keys = header.map { $0.lowercased().filter(\.isLetter) }
        func index(_ alternatives: String...) -> Int? { keys.firstIndex(where: alternatives.contains) }
        let withWrite = index("inputwcachewrite", "inputwithcachewrite")
        guard let stamp = index("date", "dateutc", "timestamp"), let model = index("model"), let output = index("output", "outputtokens"),
              let input = index("inputwocachewrite", "inputwithoutcachewrite", "inputtokens", "input") ?? withWrite else {
            throw CursorUsageImportError.invalidColumns
        }
        let explicitWrite = index("cachewrite", "cachewritetokens")
        let cacheRead = index("cacheread", "cachereadtokens")
        let eventID = index("eventid", "requestid", "id")
        var records: [ClientUsageRecord] = []
        var occurrences: [String: Int] = [:]
        while let row = rows.next() {
            func value(_ at: Int?) -> String? {
                guard let at, row.indices.contains(at) else { return nil }
                let text = row[at].trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : text
            }
            func number(_ at: Int?) -> Int64? {
                guard let raw = value(at), let n = Int64(raw.replacingOccurrences(of: ",", with: "")),
                      (0...1_000_000_000_000).contains(n) else { return nil }
                return n
            }
            guard let date = value(stamp).flatMap(Self.date), let model = value(model),
                  let rawInput = number(input), let out = number(output) else { continue }
            let write = number(explicitWrite) ?? (input != withWrite ? number(withWrite).map { max(0, $0 - rawInput) } : nil) ?? 0
            let plainInput = input == withWrite ? rawInput - write : rawInput
            guard let tokens = ClientUsageRecord.counts(input: plainInput, output: out, read: number(cacheRead) ?? 0, write: write) else { continue }
            let identity = "\(Int64(date.timeIntervalSince1970 * 1000)):\(model):\(tokens.input):\(tokens.output):\(tokens.cacheRead):\(tokens.cacheWrite)"
            occurrences[identity, default: 0] += 1
            let id = value(eventID).map { "id:\($0)" } ?? "row:\(identity):\(occurrences[identity]!)"
            records.append(.init(id: id, timestamp: date, model: model, tokens: tokens))
        }
        guard !records.isEmpty else { throw CursorUsageImportError.noUsage }
        return records
    }

    private static func date(_ text: String) -> Date? {
        if let date = ClientUsageRecord.date(text) { return date }
        let utc = text.replacingOccurrences(of: " UTC", with: "Z").replacingOccurrences(of: " ", with: "T")
        if let date = DateParse.iso8601(utc) { return date }
        return localDate.date(from: text)
    }

    private static let localDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
}

/// RFC 4180 quoting, including commas/newlines inside fields and doubled quotes.
private struct CSVRows {
    private let text: String
    private var cursor: String.Index

    init(_ text: String) {
        self.text = text
        cursor = text.startIndex
    }

    mutating func next() -> [String]? {
        guard cursor < text.endIndex else { return nil }
        var fields: [String] = []
        var field = ""
        var quoted = false
        while cursor < text.endIndex {
            let ch = text[cursor]
            text.formIndex(after: &cursor)
            if ch == "\"" {
                if quoted && cursor < text.endIndex && text[cursor] == "\"" {
                    field.append(ch)
                    text.formIndex(after: &cursor)
                } else {
                    quoted.toggle()
                }
            } else if !quoted && (ch == "," || ch.isNewline) {
                fields.append(field)
                field = ""
                if ch.isNewline { return fields }
            } else {
                field.append(ch)
            }
        }
        guard !quoted else { return nil }
        fields.append(field)
        return fields
    }
}
