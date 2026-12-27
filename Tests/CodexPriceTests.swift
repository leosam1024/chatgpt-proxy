import Foundation

func runCodexPriceTests() async throws {
    let expected = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/chatgpt-proxy-agent-proxy.json")
    guard CodexPriceCache().file == expected else { throw URLError(.badURL) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = CodexPriceCache(directory: directory)
    let feed = """
    {"version":21,"schema":1,"updated":"2026-12-22","currency":"USD","unit":"perMillionTokens",
     "models":[{"provider":"openai","id":"test","prices":{"input":2,"cachedInput":1,"output":5},
                "tiers":[{"above":100,"input":4,"output":10}]}]}
    """
    let prices = try cache.save(Data(feed.utf8), replacing: .bundled)
    for invalid in ["{}", feed.replacingOccurrences(of: "USD", with: "EUR"), feed.replacingOccurrences(of: "21,", with: "20,"),
                    feed.replacingOccurrences(of: "2026-12-22", with: "2027-02-29")] {
        do {
            _ = try cache.save(Data(invalid.utf8), replacing: prices)
            throw URLError(.cannotWriteToFile)
        } catch let error as URLError where error.code == .cannotParseResponse {}
    }
    guard let (cached, due) = await cache.load(), (21590...21601).contains(due.timeIntervalSinceNow),
          cached.estimate(model: "test", input: 100, cached: 50, write: 0, output: 10) == 0.0002,
          cached.estimate(model: "test", input: 200, cached: 0, write: 0, output: 20) == 0.001 else {
        throw URLError(.cannotDecodeContentData)
    }
    try Data(count: CodexPrice.maxFeedBytes + 1).write(to: cache.file)
    guard await cache.load() == nil else { throw URLError(.dataLengthExceedsMaximum) }
    _ = try cache.save(Data(feed.utf8), replacing: prices)
    guard await cache.load() != nil else { throw URLError(.cannotDecodeContentData) }
    print("Codex price cache tests passed")
}
