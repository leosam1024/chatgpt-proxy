import Foundation
import Darwin

private struct ConfigurationTestFailure: Error, CustomStringConvertible {
    let description: String
}

func runConfigurationTests() throws {
    var checks = 0
    func check(_ condition: @autoclosure () throws -> Bool, _ description: String) throws {
        guard try condition() else { throw ConfigurationTestFailure(description: description) }
        checks += 1
    }
    func expectFailure(_ description: String, _ operation: () throws -> Void) throws {
        do { try operation() }
        catch { checks += 1; return }
        throw ConfigurationTestFailure(description: description)
    }
    let configuration = ProxyConfiguration(host: "127.0.0.1", port: 7890, bypass: ["localhost", "*.example.test", "10.0.0.0/8"])
    for (input, expected) in [("", "127.0.0.1"), ("   ", "127.0.0.1"), (" LOCALHOST ", "localhost"), ("proxy.example.test.", "proxy.example.test."), ("xn--bcher-kva.example", "xn--bcher-kva.example"), ("192.168.1.10", "192.168.1.10"), ("::1", "::1"), ("[2001:DB8::1]", "2001:db8::1"), ("::ffff:192.0.2.1", "::ffff:192.0.2.1")] {
        try check(normalizedProxyHost(from: input) == expected, "Valid host must normalize: \(input)")
    }
    for input in ["http://localhost", "localhost:7890", "127.0.0.1:7890", "999.1.2.3", "127.1", "01.2.3.4", "[localhost]", "[::1", "::1]", "[::1]:7890", "2001:::1", "fe80::1%en0", "[fe80::1%25en0]", "user@localhost", "proxy/path", "proxy?query", "proxy#fragment", "proxy name", "proxy_name", "a..example", "-proxy.example", "proxy-.example", "localhost\n", "\tlocalhost", "local\u{0}host", String(repeating: "a", count: 64) + ".example"] {
        try check(normalizedProxyHost(from: input) == nil, "Invalid host must be rejected: \(input.debugDescription)")
    }
    try expectFailure("Invalid proxy hosts must not generate environment assignments") {
        _ = try updatedCodexEnvironmentContents(existingContents: "KEEP=yes\n", configuration: ProxyConfiguration(host: "127.0.0.1:7890", port: 7890, bypass: []))
    }
    try expectFailure("Invalid proxy ports must not generate environment assignments") {
        _ = try updatedCodexEnvironmentContents(existingContents: "", configuration: ProxyConfiguration(host: "localhost", port: 0, bypass: []))
    }
    try expectFailure("Rejected bypass rules must not generate environment assignments") {
        _ = try updatedCodexEnvironmentContents(existingContents: "", configuration: ProxyConfiguration(host: "", port: 7890, bypass: ["a\u{0}b"]))
    }
    let split = ["ChatGPT", "--proxy-server", "http=127.0.0.1:7890;https=127.0.0.1:7890", "--proxy-bypass-list", "localhost;*.test", "--", "--proxy-server=ignored"]
    try check(proxyLaunchFlags(split) == chatGPTProxyArguments(endpoint: "127.0.0.1:7890", bypass: ["localhost", "*.test"]), "Guard and consistency check agree on split proxy arguments")
    let ipv6Environment = try updatedCodexEnvironmentContents(existingContents: "", configuration: ProxyConfiguration(host: "[::1]", port: 7890, bypass: []))
    try check(ipv6Environment.contents.contains("HTTP_PROXY=\"http://[::1]:7890\""), "IPv6 environment URLs must contain exactly one pair of brackets")
    let multilineValue = "NOTE=\"first\nHTTP_PROXY=part-of-note\nlast\"\n"
    let oldContents = "# preserve this comment\n" + multilineValue + "export HTTPS_PROXY=\"http://old\nproxy\"\nOTHER='literal value'\n"
    let updated = try updatedCodexEnvironmentContents(existingContents: oldContents, configuration: configuration)
    try check(updated.contents.contains(multilineValue), "A non-proxy multiline value must survive unchanged")
    try check(updated.contents.contains("OTHER='literal value'\n"), "Non-proxy assignments must survive unchanged")
    try check(!updated.contents.contains("http://old") && !updated.contents.contains("proxy\"\n"), "An old proxy multiline value must be removed as one record")
    try check(updated.removedCount == 1, "Only actual proxy assignments count as removed")
    try check(updated.contents.contains("ALL_PROXY=\"http://127.0.0.1:7890\""), "ALL_PROXY must be regenerated")
    try check(updated.contents.contains("NO_PROXY=\"localhost,.example.test,10.0.0.0/8\""), "Bypass translation must remain compatible")
    let comparison = try environmentComparison(updated.contents, configuration: configuration)
    try check(comparison.count == 8 && comparison.allSatisfy { $0.detail == "一致" }, "Generated settings match including multiline non-proxy values")
    let annotated = "export HTTP_PROXY = 'http://127.0.0.1:7890' # comment\r\nhttps_proxy=http://127.0.0.1:7890\t # proxy\r\n"
    let annotatedRows = try environmentComparison(annotated, configuration: configuration)
    try check(annotatedRows.filter { $0.detail == "一致" }.map(\.id) == ["HTTP_PROXY", "https_proxy"], "Trailing comments do not change proxy values")
    let conflicts = try environmentComparison("HTTP_PROXY=old\nHTTP_PROXY=other\nhttps_proxy=wrong\n", configuration: configuration)
    try check(conflicts.first { $0.id == "HTTP_PROXY" }?.detail == "重复定义" && conflicts.first { $0.id == "https_proxy" }?.detail.contains("冲突") == true && conflicts.first { $0.id == "HTTPS_PROXY" }?.detail == "缺失", "Distinguish duplicates, mismatches and missing keys")
    let repeated = try updatedCodexEnvironmentContents(existingContents: updated.contents, configuration: configuration)
    try check(repeated.contents == updated.contents, "Repeated .env updates must be idempotent")
    let bom = "\u{feff}KEEP=yes\n"
    let bomUpdated = try updatedCodexEnvironmentContents(existingContents: bom, configuration: configuration)
    try check(bomUpdated.contents.hasPrefix(bom), "The UTF-8 BOM and non-proxy assignment must be preserved")
    try check(try updatedCodexEnvironmentContents(existingContents: bomUpdated.contents, configuration: configuration).contents == bomUpdated.contents, "BOM updates must be idempotent")
    let crlf = "OTHER=\"line one\r\nline two\"\r\n"
    try check(try updatedCodexEnvironmentContents(existingContents: crlf, configuration: configuration).contents.hasPrefix(crlf), "Preserved multiline records retain their line endings")
    try check(dotenvQuoted("a$TOKEN") == "\"a\\$TOKEN\"", "Generated values must not interpolate environment variables")
    try expectFailure("An unterminated value must reject the entire update") {
        _ = try updatedCodexEnvironmentContents(existingContents: "KEEP=ok\nHTTP_PROXY=\"broken\n", configuration: configuration)
    }
    try expectFailure("Unsupported syntax must reject the entire update") {
        _ = try updatedCodexEnvironmentContents(existingContents: "KEEP=ok\nthis is not an assignment\n", configuration: configuration)
    }
    try expectFailure("A malformed closing quote must reject the entire update") {
        _ = try updatedCodexEnvironmentContents(existingContents: "KEEP=\"okay\"unexpected\n", configuration: configuration)
    }

    let normalTOML = "model = \"example\"\n[model_providers.first]\nbase_url = \"https://first.example/v1\" # comment\n[model_providers.second]\nbase_url = 'https://second.example'\n"
    try check(providerEndpoint(in: normalTOML)?.url == "https://first.example/v1", "The first provider must win")
    try check(providerEndpoint(in: "model_provider = 'second'\n" + normalTOML) == ProviderEndpoint(name: "second", url: "https://second.example"), "Use active provider rather than table order")
    let websocketTOML = normalTOML + "supports_websockets = true # Responses\n"
    try check(providerEndpoint(in: "model_provider = 'second'\n" + websocketTOML)?.supportsWebSockets == true, "Read WebSocket capability from the selected provider")
    try check(providerEndpoint(in: websocketTOML)?.supportsWebSockets == false, "An inactive provider must not enable WebSockets")
    try check(providerEndpoint(in: "[model_providers.first]\nsupports_websockets=true\nbase_url='https://first.example/v1'\n")?.supportsWebSockets == true, "Capability can precede base_url")
    try check(providerEndpoint(in: "model_provider = 'missing'\n" + normalTOML) == nil, "Never probe a stale inactive provider")
    let multilineTOML = "note = '''\n[model_providers.fake]\nbase_url = \"https://wrong.example\"\n'''\n" + normalTOML
    try check(providerEndpoint(in: multilineTOML)?.url == "https://first.example/v1", "Table-looking text in a multiline string must be ignored")
    try check(providerEndpoint(in: "note = \"\"\"\n[model_providers.fake]\nbase_url = 'https://wrong.example'\n\"\"\"\n" + normalTOML)?.url == "https://first.example/v1", "Basic multiline strings must also be ignored")
    try check(providerEndpoint(in: "[model_providers.first.http_headers]\nbase_url = 'https://wrong.example'\n")?.url == nil, "A provider child table must not supply base_url")
    try check(providerEndpoint(in: "[model_providers.first.http_headers]\nbase_url = 'https://wrong.example'\n[model_providers.first]\nbase_url = 'https://first.example'\n")?.url == "https://first.example", "Child tables may appear before their provider root")
    try check(providerEndpoint(in: "[model_providers.first]\nname='missing-url'\n[model_providers.second]\nbase_url='https://second.example'\n")?.url == nil, "Do not fall back to the second provider")
    try check(providerEndpoint(in: "[ model_providers . \"custom.provider\" ]\n\"base_url\"='https://quoted.example/v1'\n")?.url == "https://quoted.example/v1", "Quoted provider and field names are valid")
    try check(providerEndpoint(in: normalTOML + "broken = [\n")?.url == nil, "Malformed trailing content must fail closed")
    try check(providerEndpoint(in: normalTOML + "not an assignment\n")?.url == nil, "Invalid trailing statements must fail closed")
    try check(providerEndpoint(in: normalTOML + "invalid = not-a-string\n")?.url == nil, "Unknown bare values must fail closed")
    try check(providerEndpoint(in: "[model_providers.a]\nbase_url='https://example.test'\nretries=3\nscale=1.5\nenabled=true\ntags=['a', 'b']\n")?.url == "https://example.test", "Common unrelated scalar and collection values are supported")
    try check(providerEndpoint(in: "[model_providers.a]\nbase_url='https://one.example'\nbase_url='https://two.example'\n")?.url == nil, "Duplicate base_url must fail closed")
    for badURL in ["file:///tmp/example", "https://user:password@example.test", "https://example.test:99999", "https://example.test:18446744073709551615", "https://example.test/#fragment"] {
        try check(providerEndpoint(in: "[model_providers.a]\nbase_url='\(badURL)'\n")?.url == nil, "Reject an invalid custom URL")
    }
    try check(providerEndpoint(in: "[model_providers.a]\nbase_url=\"https://example.test/\\u0076\\u0031\"\n")?.url == "https://example.test/v1", "TOML Unicode escapes should decode")

    let privateURL = "https://example.test:9443/v1/%2Fmodels?api_key=private-key&token=private-token"
    let privateTOML = "[model_providers.private]\nbase_url='\(privateURL)'\n"
    let privateEndpoint = providerEndpoint(in: privateTOML)
    try check(privateEndpoint == ProviderEndpoint(name: "private", url: "https://example.test:9443/v1/%2Fmodels", hasRedactedQuery: true), "Strip all query parameters before URLs enter the model; preserve the port and encoded path")
    try check(providerEndpoint(in: normalTOML)?.hasRedactedQuery == false, "Ordinary provider addresses must not show a privacy warning")
    try check(providerEndpoint(in: "[model_providers.a]\nbase_url='https://example.test/v1?'\n")?.url == "https://example.test/v1", "An empty query must also be removed")

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("chatgpt-proxy-config-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let environment = root.appendingPathComponent(".env")
    let backup = root.appendingPathComponent(".env.chatgpt-proxy.bak")
    let config = root.appendingPathComponent("config.toml")
    let invalidHome = root.appendingPathComponent("must-not-be-created", isDirectory: true)
    try expectFailure("Invalid configuration must fail before any filesystem mutation") {
        _ = try updateCodexEnvironment(configuration: ProxyConfiguration(host: "localhost:7890", port: 7890, bypass: []), homeURL: invalidHome)
    }
    try check(!FileManager.default.fileExists(atPath: invalidHome.path), "Rejected configuration must not create its destination directory")
    try check(loadProviderEndpoint(homeURL: root)?.url == nil, "Missing config.toml must be ignored")
    try Data(normalTOML.utf8).write(to: config)
    try check(loadProviderEndpoint(homeURL: root)?.url == "https://first.example/v1", "Read a real isolated config.toml")
    try privateTOML.write(to: config, atomically: true, encoding: .utf8)
    try check(loadProviderEndpoint(homeURL: root) == privateEndpoint, "Loading must expose only a sanitized provider address")
    try check(String(contentsOf: config) == privateTOML, "Privacy filtering must not rewrite config.toml")
    try FileManager.default.removeItem(at: config)
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
    try check(loadProviderEndpoint(homeURL: root)?.url == nil, "Directories must not be read as config files")
    try FileManager.default.removeItem(at: config)
    guard mkfifo(config.path, 0o600) == 0 else { throw ConfigurationTestFailure(description: "Could not create a FIFO fixture") }
    try check(loadProviderEndpoint(homeURL: root)?.url == nil, "Named pipes must not block config loading")

    let created = try updateCodexEnvironment(configuration: configuration, homeURL: root)
    try check(created.backupPath == nil, "Creating an empty environment needs no backup")
    try check(try FileManager.default.attributesOfItem(atPath: environment.path)[.posixPermissions] as? NSNumber == NSNumber(value: 0o600), "The generated .env must use mode 0600")
    let windows = Data("\u{feff}KEEP=yes\r\n".utf8)
    try windows.write(to: environment)
    _ = try updateCodexEnvironment(configuration: configuration, homeURL: root)
    let windowsResult = try Data(contentsOf: environment)
    try check(windowsResult.starts(with: windows) && windowsResult.suffix(2) == Data([13, 10]), "An actual file update keeps the UTF-8 BOM and CRLF style")
    let invalidBytes = Data([0x4b, 0x3d, 0xff])
    try invalidBytes.write(to: environment)
    try expectFailure("Invalid UTF-8 must not be repaired or rewritten") { _ = try updateCodexEnvironment(configuration: configuration, homeURL: root) }
    try check(try Data(contentsOf: environment) == invalidBytes && Data(contentsOf: backup) == windows, "Invalid UTF-8 must not change either file")
    try Data(oldContents.utf8).write(to: environment)
    let modified = try updateCodexEnvironment(configuration: configuration, homeURL: root)
    try check(modified.backupPath == backup.path, "Existing nonempty content must be backed up")
    try check(try Data(contentsOf: backup) == Data(oldContents.utf8), "The backup must exactly match the original bytes")
    try check(try String(contentsOf: environment, encoding: .utf8) == updated.contents, "The actual update must match the parsed result")
    try check(created.didChange && modified.didChange, "Creation and changed contents must report a write")
    let previousModification = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes([.modificationDate: previousModification], ofItemAtPath: environment.path)
    let unchanged = try updateCodexEnvironment(configuration: configuration, homeURL: root)
    try check(!unchanged.didChange && unchanged.backupPath == nil && unchanged.removedProxyEntryCount == 0, "Unchanged contents must report no write or new backup")
    try check(try FileManager.default.attributesOfItem(atPath: environment.path)[.modificationDate] as? Date == previousModification, "An unchanged .env must not be rewritten")
    try check(try Data(contentsOf: backup) == Data(oldContents.utf8), "A repeated sync must preserve the prior backup")

    let addedBypass = ProxyConfiguration(host: configuration.host, port: configuration.port, bypass: configuration.bypass + ["*.added.test"])
    let added = try updateCodexEnvironment(configuration: addedBypass, homeURL: root)
    let addedContents = try String(contentsOf: environment, encoding: .utf8)
    try check(added.didChange && addedContents.contains("NO_PROXY=\"localhost,.example.test,10.0.0.0/8,.added.test\"") && addedContents.contains("no_proxy=\"localhost,.example.test,10.0.0.0/8,.added.test\""), "Adding a bypass rule must update both environment keys")
    try check(addedContents.contains(multilineValue) && addedContents.contains("OTHER='literal value'\n"), "Bypass changes must preserve unrelated environment variables")
    let removed = try updateCodexEnvironment(configuration: configuration, homeURL: root)
    let removedContents = try String(contentsOf: environment, encoding: .utf8)
    try check(removed.didChange && removedContents == updated.contents, "Removing a bypass rule must restore the generated values and preserve unrelated entries")
    let malformed = Data("KEEP='unterminated\n".utf8)
    try malformed.write(to: environment)
    let priorBackup = try Data(contentsOf: backup)
    try expectFailure("Malformed input must stop before writing either file") { _ = try updateCodexEnvironment(configuration: configuration, homeURL: root) }
    try check(try Data(contentsOf: environment) == malformed, "A failed update must preserve the original file")
    try check(try Data(contentsOf: backup) == priorBackup, "A failed update must preserve the existing backup")

    let nearLimit = Data(("#" + String(repeating: "x", count: 1_048_500) + "\n").utf8)
    try nearLimit.write(to: environment)
    try expectFailure("A successful update must never leave an unreadable oversized .env") {
        _ = try updateCodexEnvironment(configuration: configuration, homeURL: root)
    }
    try check(try Data(contentsOf: environment) == nearLimit && Data(contentsOf: backup) == priorBackup, "An oversized result must preserve both files")

    try FileManager.default.removeItem(at: environment)
    let target = root.appendingPathComponent("linked.env")
    try Data("KEEP=linked\n".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: environment, withDestinationURL: target)
    _ = try updateCodexEnvironment(configuration: configuration, homeURL: root)
    try check(try FileManager.default.destinationOfSymbolicLink(atPath: environment.path) == target.path, "Updating a symlink must preserve the link")
    try check(try String(contentsOf: target, encoding: .utf8).contains("KEEP=linked"), "Updating a symlink preserves non-proxy data in its target")
    let linked = try readCodexEnvironment(homeURL: root)
    try check(try linked.data == Data(contentsOf: target), "Diagnostics must read the same symlink target as the updater")
    try FileManager.default.removeItem(at: target)
    try expectFailure("A dangling .env symlink must not be replaced") { _ = try updateCodexEnvironment(configuration: configuration, homeURL: root) }
    let occupied = root.appendingPathComponent("occupied")
    try Data("preserve".utf8).write(to: occupied)
    try expectFailure("An unexpected destination must never be replaced") { try writePrivateConfigurationData(Data("new".utf8), to: occupied, previous: nil) }
    try check(try String(contentsOf: occupied, encoding: .utf8) == "preserve", "The exclusive rename must preserve occupied destinations")
    try expectFailure("A changed file must not be overwritten") { try writePrivateConfigurationData(Data("new".utf8), to: occupied, previous: Data("stale".utf8)) }
    let originalBackup = try Data(contentsOf: backup)
    try expectFailure("A failed replacement should roll back its backup") {
        try replaceWithPrivateBackup(Data("new".utf8), at: occupied, previous: Data("stale".utf8), backup: backup, previousBackup: originalBackup)
    }
    try check(try Data(contentsOf: backup) == originalBackup && Data(contentsOf: occupied) == Data("preserve".utf8), "A stale update must preserve the file and previous undo point")
    print("Configuration tests passed: \(checks) checks")
}

#if CONFIGURATION_STANDALONE
@main
struct ConfigurationTestRunner {
    static func main() throws { try runConfigurationTests() }
}
#endif
