import Foundation

// Standard USD / million tokens. Agent Speed spec/assets/prices.json v20 (2026-12-21).
// https://github.com/zoefix/agent-speed/tree/7c3a6373a0f688965d553614e3e44c872e9bafeb
/*
MIT License

Copyright (c) 2026 zoefix

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/
struct CodexPrice: Sendable {
    private typealias Rate = (input: Double, read: Double, write: Double, output: Double)
    private static let bundledRates: [String: Rate] = [
        "gpt-6.3-astra": (8, 0.4, 10, 40),
        "gpt-6.3-astra:long": (16, 0.8, 20, 60),
        "gpt-6.2-astra": (8, 0.4, 10, 40),
        "gpt-6.2-astra:long": (16, 0.8, 20, 60),
        "gpt-6.2-sol": (2, 0.1, 2.5, 10),
        "gpt-6.2-sol:long": (4, 0.2, 5, 15),
        "gpt-6-astra": (10, 1, 12.5, 50),
        "gpt-6-astra:long": (20, 2, 25, 75),
        "gpt-6.1-sol": (2, 0.1, 2.5, 10),
        "gpt-6.1-sol:long": (4, 0.2, 5, 15),
        "gpt-6.1-terra": (1, 0.05, 1.25, 5),
        "gpt-6.1-terra:long": (2, 0.1, 2.5, 7.5),
        "gpt-6-sol": (2, 0.2, 2.5, 10),
        "gpt-6-sol:long": (4, 0.4, 5, 15),
        "gpt-6-luna": (0.1, 0.01, 0.125, 0.5),
        "gpt-6-luna:long": (0.2, 0.02, 0.25, 0.75),
        "gpt-5.6-sol": (4, 0.4, 5, 20),
        "gpt-5.6-sol:long": (8, 0.8, 10, 30),
        "gpt-5.6-terra": (2, 0.2, 2.5, 12),
        "gpt-5.6-terra:long": (4, 0.4, 5, 18),
        "gpt-5.6-luna": (0.2, 0.02, 0.25, 1.2),
        "gpt-5.6-luna:long": (0.4, 0.04, 0.5, 1.8),
        "gpt-5.6-cyber": (12.5, 1.25, 15.625, 75),
        "gpt-5.5": (5, 0.5, 5, 30),
        "gpt-5.5:long": (10, 1, 10, 45),
        "gpt-5.5-pro": (30, 30, 30, 180),
        "gpt-5.5-pro:long": (60, 60, 60, 270),
        "gpt-5.4": (2.5, 0.25, 2.5, 15),
        "gpt-5.4:long": (5, 0.5, 5, 22.5),
        "gpt-5.4-pro": (30, 30, 30, 180),
        "gpt-5.4-pro:long": (60, 60, 60, 270),
        "gpt-5.4-mini": (0.75, 0.075, 0.75, 4.5),
        "gpt-5.4-nano": (0.2, 0.02, 0.2, 1.25),
        "gpt-5.3-codex": (1.75, 0.175, 1.75, 14),
        "gpt-5.3-chat-latest": (1.75, 0.175, 1.75, 14),
        "gpt-5.2": (1.75, 0.175, 1.75, 14),
        "gpt-5.2-pro": (21, 21, 21, 168),
        "gpt-5.2-codex": (1.75, 0.175, 1.75, 14),
        "gpt-5.2-chat-latest": (1.75, 0.175, 1.75, 14),
        "gpt-5.1": (1.25, 0.125, 1.25, 10),
        "gpt-5.1-codex": (1.25, 0.125, 1.25, 10),
        "gpt-5.1-codex-max": (1.25, 0.125, 1.25, 10),
        "gpt-5.1-codex-mini": (0.25, 0.025, 0.25, 2),
        "gpt-5.1-chat-latest": (1.25, 0.125, 1.25, 10),
        "gpt-5": (1.25, 0.125, 1.25, 10),
        "gpt-5-codex": (1.25, 0.125, 1.25, 10),
        "gpt-5-mini": (0.25, 0.025, 0.25, 2),
        "gpt-5-nano": (0.05, 0.005, 0.05, 0.4),
        "gpt-5-pro": (15, 15, 15, 120),
        "gpt-5-chat-latest": (1.25, 0.125, 1.25, 10),
        "chat-latest": (5, 0.5, 5, 30),
        "codex-mini-latest": (1.5, 0.375, 1.5, 6),
        "o3": (2, 0.5, 2, 8),
        "o3-pro": (20, 20, 20, 80),
        "o4-mini": (1.1, 0.275, 1.1, 4.4),
        "o3-mini": (1.1, 0.55, 1.1, 4.4),
        "o1": (15, 7.5, 15, 60),
        "gpt-4.1": (2, 0.5, 2, 8),
        "gpt-4.1-mini": (0.4, 0.1, 0.4, 1.6),
        "gpt-4.1-nano": (0.1, 0.025, 0.1, 0.4),
        "gpt-4o": (2.5, 1.25, 2.5, 10),
        "gpt-4o-2024-05-13": (5, 5, 5, 15),
        "gpt-4o-mini": (0.15, 0.075, 0.15, 0.6),
    ]

    static let bundled = CodexPrice()
    static let maxFeedBytes = 2_000_000
    private var rates = bundledRates
    private var tiers: [String: [(above: Int, rate: Rate)]] = [:]
    private(set) var updated = "2026-12-21"
    private(set) var version = 20

    private init() {
        for (key, rate) in rates where key.hasSuffix(":long") {
            tiers[String(key.dropLast(5))] = [(272_000, rate)]
        }
    }

    private struct Feed: Decodable {
        let schema, version: Int
        let currency, unit, updated: String
        let models: [Model]
        struct Model: Decodable {
            let id, provider: String
            let prices: Price?
            let tiers: [Price]?
        }
        struct Price: Decodable {
            let above: Int?
            let input, output, cachedInput, cacheWrite: Double?
            var rate: Rate? {
                guard let input, let output else { return nil }
                let read = cachedInput ?? input, write = cacheWrite ?? input
                guard [input, output, read, write].allSatisfy({ (0...10_000).contains($0) }) else { return nil }
                return (input, read, write, output)
            }
        }
    }

    init?(data: Data) {
        let dateFormat = Date.ISO8601FormatStyle().year().month().day()
        guard data.count <= Self.maxFeedBytes, let feed = try? JSONDecoder().decode(Feed.self, from: data),
              feed.schema == 1, feed.currency == "USD", feed.unit == "perMillionTokens",
              feed.version >= version, feed.updated >= updated, feed.updated.count == 10,
              let date = try? dateFormat.parse(feed.updated), dateFormat.format(date) == feed.updated else { return nil }
        rates = [:]
        for model in feed.models where model.provider == "openai" {
            let id = model.id.lowercased()
            guard !id.isEmpty, rates[id] == nil, let rate = model.prices?.rate else { return nil }
            rates[id] = rate
            for tier in model.tiers ?? [] {
                guard let above = tier.above, above > 0, let tierRate = tier.rate else { return nil }
                tiers[id, default: []].append((above, tierRate))
            }
            tiers[id]?.sort { $0.above > $1.above }
        }
        guard !rates.isEmpty else { return nil }
        updated = feed.updated
        version = feed.version
    }

    func estimate(model: String?, input: Int, cached: Int, write: Int, output: Int) -> Double? {
        guard var id = model?.lowercased() else { return nil }
        if id.hasPrefix("openai/") { id.removeFirst(7) }
        if rates[id] == nil, let suffix = id.range(of: #"-[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) {
            id.removeSubrange(suffix)
        }
        guard let base = rates[id] else { return nil }
        let rate = tiers[id]?.first { input > $0.above }?.rate ?? base
        let read = min(input, max(0, cached))
        let written = min(input - read, max(0, write))
        let uncached = Double(input - read - written) * rate.input
        let cache = Double(read) * rate.read + Double(written) * rate.write
        return (uncached + cache + Double(output) * rate.output) / 1_000_000
    }
}

struct CodexPriceCache: Sendable {
    static let interval: TimeInterval = 6 * 3600
    static let source = URL(string: "https://raw.githubusercontent.com/zoefix/agent-speed/main/spec/assets/prices.json")!
    let file: URL

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)) {
        file = directory.appendingPathComponent("chatgpt-proxy-agent-proxy.json")
    }

    func load() async -> (CodexPrice, Date)? {
        guard let metadata = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
              metadata.isRegularFile == true, let size = metadata.fileSize, size <= CodexPrice.maxFeedBytes,
              let date = metadata.contentModificationDate,
              let data = try? Data(contentsOf: file), let prices = CodexPrice(data: data) else { return nil }
        return (prices, date.addingTimeInterval(Self.interval))
    }

    func save(_ data: Data, replacing current: CodexPrice) throws -> CodexPrice {
        guard let prices = CodexPrice(data: data), prices.version >= current.version, prices.updated >= current.updated else {
            throw URLError(.cannotParseResponse)
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == data.count, (try? Data(contentsOf: file)) == data {
            try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        } else {
            try data.write(to: file, options: .atomic)
        }
        return prices
    }

    func download(replacing current: CodexPrice) async throws -> CodexPrice {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 3
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.metadata(for: URLRequest(url: Self.source), limit: CodexPrice.maxFeedBytes)
        guard response.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try save(data, replacing: current)
    }
}
