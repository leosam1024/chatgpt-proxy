import Foundation
import Darwin

struct ProxyConfiguration: Sendable {
    let host: String
    let port: Int
    let bypass: [String]
}

struct CodexEnvironmentUpdateResult {
    let path: String
    let backupPath: String?
    let removedProxyEntryCount: Int
    var didChange = true
}

let codexEnvironmentManagedMarker = "# Managed by ChatGPT Proxy"
let proxyEnvironmentKeys: Set<String> = ["http_proxy", "https_proxy", "all_proxy", "no_proxy"]

func proxyEndpoint(for configuration: ProxyConfiguration) -> String {
    let host = configuration.host.contains(":") && !configuration.host.hasPrefix("[") ? "[\(configuration.host)]" : configuration.host
    return "\(host):\(configuration.port)"
}

extension URLComponents {
    var hasValidServicePort: Bool {
        // Foundation also returns nil for an explicit port larger than Int.max.
        if let port { return (1...65535).contains(port) }
        return rangeOfPort == nil
    }
}

private func configurationError(_ message: String) -> NSError {
    NSError(domain: "ChatGPTProxy.Configuration", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

func normalizedProxyHost(from value: String) -> String? {
    guard !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
    var host = value.trimmingCharacters(in: .whitespaces)
    if host.isEmpty { return "127.0.0.1" }
    let bracketed = host.hasPrefix("[") || host.hasSuffix("]")
    if bracketed {
        guard host.hasPrefix("["), host.hasSuffix("]"), host.count > 2 else { return nil }
        host.removeFirst()
        host.removeLast()
    }
    if host.contains(":") {
        // Scoped IPv6 needs different escaping in URLs and Chromium flags. Reject it until both paths support it.
        var address = in6_addr()
        guard !host.contains("%"), host.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
        return host.lowercased()
    }
    guard !bracketed, host.utf8.count <= 253 else { return nil }
    if host.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }) {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4, octets.allSatisfy({ octet in
            guard let value = Int(octet) else { return false }
            return (0...255).contains(value) && String(value) == String(octet)
        }) else { return nil }
        var address = in_addr()
        return host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 ? host : nil
    }
    let name = host.hasSuffix(".") ? String(host.dropLast()) : host
    let labels = name.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.allSatisfy({ label in
        !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
        label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
    }) else { return nil }
    return host.lowercased()
}

private func checkedProxyConfiguration(_ configuration: ProxyConfiguration) throws -> ProxyConfiguration {
    guard let host = normalizedProxyHost(from: configuration.host), (1...65535).contains(configuration.port) else {
        throw configurationError("代理地址或端口无效，未进行修改。地址只能包含主机名或 IP，不能包含协议或端口；暂不支持带作用域的 IPv6。")
    }
    guard configuration.bypass.allSatisfy(isValidBypassEntry) else {
        throw configurationError("跳过代理规则包含无效字符，未更新 .env。")
    }
    return ProxyConfiguration(host: host, port: configuration.port, bypass: configuration.bypass)
}

func environmentBypassList(from entries: [String]) -> String {
    entries.filter { $0 != "<local>" }.map { $0.hasPrefix("*.") ? String($0.dropFirst()) : $0 }.joined(separator: ",")
}

func dotenvQuoted(_ value: String) -> String {
    let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "$", with: "\\$")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r")
    return "\"\(escaped)\""
}

// Only keep proxy values for comparison. Preserve unrelated multiline assignments as written.
func parseDotenv(_ contents: String) throws -> (retained: String, proxyValues: [String: [String]]) {
    guard !contents.utf8.contains(0) else { throw configurationError("现有 .env 包含 NUL 字符，未进行修改。") }
    let characters = Array(contents.hasPrefix("\u{feff}") ? String(contents.dropFirst()) : contents)
    var retained = ""
    var blankLines = ""
    var proxyValues: [String: [String]] = [:]
    var cursor = 0
    func retain(_ record: ArraySlice<Character>) {
        retained += blankLines
        blankLines = ""
        retained.append(contentsOf: record)
    }
    func isHorizontalWhitespace(_ character: Character) -> Bool { character == " " || character == "\t" }
    func isKeyCharacter(_ character: Character) -> Bool { character.isASCII && (character.isLetter || character.isNumber || character == "_") }
    while cursor < characters.count {
        let start = cursor
        while cursor < characters.count, isHorizontalWhitespace(characters[cursor]) { cursor += 1 }
        if cursor == characters.count || characters[cursor].isNewline {
            if cursor < characters.count { cursor += 1 }
            blankLines.append(contentsOf: characters[start..<cursor])
            continue
        }
        if characters[cursor] == "#" {
            while cursor < characters.count, !characters[cursor].isNewline { cursor += 1 }
            if cursor < characters.count { cursor += 1 }
            let comment = characters[start..<cursor]
            if String(comment).trimmingCharacters(in: .whitespacesAndNewlines) != codexEnvironmentManagedMarker { retain(comment) }
            continue
        }
        if cursor + 6 < characters.count, String(characters[cursor..<cursor + 6]) == "export", isHorizontalWhitespace(characters[cursor + 6]) {
            cursor += 6
            while cursor < characters.count, isHorizontalWhitespace(characters[cursor]) { cursor += 1 }
        }
        let keyStart = cursor
        while cursor < characters.count, isKeyCharacter(characters[cursor]) { cursor += 1 }
        let key = String(characters[keyStart..<cursor])
        guard let first = key.first, first == "_" || (first.isASCII && first.isLetter) else {
            throw configurationError("现有 .env 包含无法安全解析的赋值，未进行修改。请检查文件格式。")
        }
        while cursor < characters.count, isHorizontalWhitespace(characters[cursor]) { cursor += 1 }
        guard cursor < characters.count, characters[cursor] == "=" else {
            throw configurationError("现有 .env 的 \(key) 缺少等号，未进行修改。")
        }
        cursor += 1
        while cursor < characters.count, isHorizontalWhitespace(characters[cursor]) { cursor += 1 }
        let valueStart = cursor
        let valueEnd: Int
        if cursor < characters.count, characters[cursor] == "\"" || characters[cursor] == "'" {
            let quote = characters[cursor]
            cursor += 1
            var closed = false
            while cursor < characters.count {
                let character = characters[cursor]
                cursor += 1
                if quote == "\"", character == "\\", cursor < characters.count { cursor += 1 }
                else if character == quote { closed = true; break }
            }
            guard closed else { throw configurationError("现有 .env 的 \(key) 引号未闭合，未进行修改。") }
            valueEnd = cursor
            while cursor < characters.count, isHorizontalWhitespace(characters[cursor]) { cursor += 1 }
            guard cursor == characters.count || characters[cursor].isNewline || characters[cursor] == "#" else {
                throw configurationError("现有 .env 的 \(key) 引号后包含无法安全解析的内容，未进行修改。")
            }
        } else {
            var escaped = false
            while cursor < characters.count, !characters[cursor].isNewline {
                let character = characters[cursor]
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "#", cursor == valueStart || isHorizontalWhitespace(characters[cursor - 1]) { break }
                else if character == "\"" || character == "'" {
                    throw configurationError("现有 .env 的 \(key) 使用不支持的混合引号，未进行修改。请将整个值放在一对引号内。")
                }
                cursor += 1
            }
            guard !escaped else { throw configurationError("现有 .env 的 \(key) 使用不支持的续行，未进行修改。") }
            valueEnd = cursor
        }
        while cursor < characters.count, !characters[cursor].isNewline { cursor += 1 }
        if cursor < characters.count { cursor += 1 }
        if proxyEnvironmentKeys.contains(key.lowercased()) {
            proxyValues[key, default: []].append(String(characters[valueStart..<valueEnd]).trimmingCharacters(in: .whitespaces))
        } else {
            retain(characters[start..<cursor])
        }
    }
    return (retained, proxyValues)
}

func proxyVariables(_ configuration: ProxyConfiguration) -> [(String, String)] {
    let proxy = "http://\(proxyEndpoint(for: configuration))"
    let bypass = environmentBypassList(from: configuration.bypass)
    return ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"].map { ($0, proxy) }
        + [("NO_PROXY", bypass), ("no_proxy", bypass)]
}

func updatedCodexEnvironmentContents(existingContents: String, configuration: ProxyConfiguration) throws -> (contents: String, removedCount: Int) {
    let configuration = try checkedProxyConfiguration(configuration)
    let parsed = try parseDotenv(existingContents)
    let newline = existingContents.first(where: \.isNewline) == "\r\n" ? "\r\n" : "\n"
    var result = parsed.retained
    if !result.isEmpty {
        if result.last?.isNewline != true { result += newline }
        result += newline
    }
    result += codexEnvironmentManagedMarker + newline
    for (key, value) in proxyVariables(configuration) {
        result += "\(key)=\(dotenvQuoted(value))" + newline
    }
    if existingContents.hasPrefix("\u{feff}") { result = "\u{feff}" + result }
    return (result, parsed.proxyValues.values.reduce(0) { $0 + $1.count })
}

func codexHomeURL() throws -> URL {
    if let configuredHome = ProcessInfo.processInfo.environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !configuredHome.isEmpty {
        let expandedPath = NSString(string: configuredHome).expandingTildeInPath
        guard expandedPath.hasPrefix("/") else { throw configurationError("CODEX_HOME 必须是绝对路径。") }
        let url = URL(fileURLWithPath: expandedPath, isDirectory: true).standardizedFileURL
        guard url.resolvingSymlinksInPath().path != "/" else { throw configurationError("CODEX_HOME 不能指向文件系统根目录。") }
        return url
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
}

func readCodexEnvironment(homeURL: URL) throws -> (url: URL, data: Data?) {
    let url = homeURL.appendingPathComponent(".env", isDirectory: false)
    let isLink = (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    let destination = isLink ? url.resolvingSymlinksInPath() : url
    let data = try readProxySettingsData(destination)
    if isLink, data == nil {
        throw configurationError(".env 是目标不存在的符号链接，未进行修改。")
    }
    return (destination, data)
}

func updateCodexEnvironment(configuration: ProxyConfiguration, homeURL: URL) throws -> CodexEnvironmentUpdateResult {
    let environmentURL = homeURL.appendingPathComponent(".env", isDirectory: false)
    let backupURL = homeURL.appendingPathComponent(".env.chatgpt-proxy.bak", isDirectory: false)
    let (writableEnvironmentURL, existingData) = try readCodexEnvironment(homeURL: homeURL)
    let existingContents: String
    if let existingData {
        guard let decoded = configurationText(existingData) else { throw configurationError("现有 .env 不是 UTF-8 文本，未进行修改。") }
        existingContents = decoded
    } else { existingContents = "" }
    // Parse before writing the backup or the destination so malformed input leaves both untouched.
    let updated = try updatedCodexEnvironmentContents(existingContents: existingContents, configuration: configuration)
    let updatedData = Data(updated.contents.utf8)
    guard updatedData.count <= proxySettingsMaximumSize else {
        throw configurationError("更新后的 .env 将超过 1 MiB，请缩短跳过代理列表。原文件和备份均未修改。")
    }
    if existingData == updatedData {
        return CodexEnvironmentUpdateResult(path: environmentURL.path, backupPath: nil, removedProxyEntryCount: 0, didChange: false)
    }
    var backupPath: String?
    if let existingData, !existingData.isEmpty {
        try replaceWithPrivateBackup(updatedData, at: writableEnvironmentURL, previous: existingData, backup: backupURL, previousBackup: readProxySettingsData(backupURL))
        backupPath = backupURL.path
    } else {
        try writePrivateConfigurationData(updatedData, to: writableEnvironmentURL, previous: existingData)
    }
    return CodexEnvironmentUpdateResult(path: environmentURL.path, backupPath: backupPath, removedProxyEntryCount: updated.removedCount)
}

func updateCodexEnvironment(configuration: ProxyConfiguration) throws -> CodexEnvironmentUpdateResult {
    try updateCodexEnvironment(configuration: configuration, homeURL: codexHomeURL())
}
