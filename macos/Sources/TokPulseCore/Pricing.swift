import Foundation

public struct PriceRates: Codable, Equatable, Sendable {
    public var input: Double
    public var output: Double
    public var cacheWrite5m: Double?
    public var cacheWrite1h: Double?
    public var cacheRead: Double?
    public var cachedInput: Double?
}

public struct PriceTier: Codable, Equatable, Sendable {
    public var thresholdTokens: Int64
    public var input: Double
    public var output: Double
    public var cacheWrite5m: Double?
    public var cacheWrite1h: Double?
    public var cacheRead: Double?
    public var cachedInput: Double?
    var rates: PriceRates { .init(input: input, output: output, cacheWrite5m: cacheWrite5m, cacheWrite1h: cacheWrite1h, cacheRead: cacheRead, cachedInput: cachedInput) }
}

public struct ModelPrice: Codable, Equatable, Sendable {
    public var key: String
    public var provider: String
    public var input: Double
    public var output: Double
    public var cacheWrite5m: Double?
    public var cacheWrite1h: Double?
    public var cacheRead: Double?
    public var cachedInput: Double?
    public var tier: PriceTier?
    public var fastMultiplier: Double?
    var rates: PriceRates { .init(input: input, output: output, cacheWrite5m: cacheWrite5m, cacheWrite1h: cacheWrite1h, cacheRead: cacheRead, cachedInput: cachedInput) }
}

public struct PricingTable: Sendable {
    public let models: [ModelPrice]   // sorted by key length, longest first
    public let updated: String

    struct File: Codable { var updated: String; var models: [ModelPrice] }

    public init(data: Data) throws {
        let f = try JSONDecoder().decode(File.self, from: data)
        models = f.models.sorted { $0.key.count > $1.key.count }
        updated = f.updated
    }

    public static let bundled: PricingTable = {
        guard let url = Bundle.module.url(forResource: "pricing", withExtension: "json"),
              let data = try? Data(contentsOf: url), let t = try? PricingTable(data: data) else {
            fatalError("pricing.json missing from TokPulseCore resources")
        }
        return t
    }()

    /// Lowercase; strip provider/region prefixes, "@version", "-v1:0", "[1m]" and date suffixes.
    public static func normalize(_ raw: String) -> String {
        var s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if let r = s.range(of: "[") { s = String(s[..<r.lowerBound]) }
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        for p in ["global.", "us.", "eu.", "apac.", "jp.", "au."] where s.hasPrefix(p) { s.removeFirst(p.count) }
        if s.hasPrefix("anthropic.") { s.removeFirst("anthropic.".count) }
        if let at = s.firstIndex(of: "@") { s = String(s[..<at]) }
        if let r = s.range(of: #"-v\d+(:\d+)?$"#, options: .regularExpression) { s.removeSubrange(r) }
        if let r = s.range(of: #"-\d{8}$"#, options: .regularExpression) { s.removeSubrange(r) }
        if let r = s.range(of: #"-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) { s.removeSubrange(r) }
        return s.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "_", with: "-")
    }

    public func price(for model: String) -> ModelPrice? {
        let n = Self.normalize(model)
        // Exact match, or the longest key followed by "-<letter>" (variants such as -codex, -fast,
        // -thinking). A following digit means a different version, which must not inherit a price.
        for m in models {
            if n == m.key { return m }
            if n.hasPrefix(m.key + "-") {
                let rest = n.dropFirst(m.key.count + 1)
                if let c = rest.first, c.isLetter { return m }
            }
        }
        return nil
    }

    /// Cost of one request (or aggregated tokens of one tier bucket).
    public func cost(model: String, tokens t: TokenCounts, longContext: Bool = false) -> Double? {
        guard let p = price(for: model) else { return nil }
        let r = (longContext ? p.tier?.rates : nil) ?? p.rates
        let m = 1_000_000.0
        let w5: Double = r.cacheWrite5m ?? r.input * 1.25
        let w1: Double = r.cacheWrite1h ?? r.input * 2
        let read: Double = r.cacheRead ?? r.cachedInput ?? r.input * 0.1
        var c: Double = Double(t.input) * r.input
        c += Double(t.output) * r.output
        c += Double(t.cacheWrite5m) * w5
        c += Double(t.cacheWrite1h) * w1
        c += Double(t.cacheRead) * read
        return c / m
    }

    /// Whether a single request with this prompt size falls in the long-context tier.
    public func isLongContext(model: String, promptTokens: Int64) -> Bool {
        guard let tier = price(for: model)?.tier else { return false }
        return promptTokens > tier.thresholdTokens
    }
}
