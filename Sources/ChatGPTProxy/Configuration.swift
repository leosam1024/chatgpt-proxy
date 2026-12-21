import Foundation
import Darwin

private let maximumConfigurationBytes = 1_048_576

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

func proxyEnvironmentKey(in line: String) -> String? {
    var assignment = line.trimmingCharacters(in: .whitespaces)
    guard !assignment.isEmpty, !assignment.hasPrefix("#") else { return nil }
    let exportParts = assignment.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
    if exportParts.first == "export", exportParts.count == 2 { assignment = String(exportParts[1]).trimmingCharacters(in: .whitespaces) }
    guard let equalsIndex = assignment.firstIndex(of: "=") else { return nil }
    let key = assignment[..<equalsIndex].trimmingCharacters(in: .whitespaces)
    return proxyEnvironmentKeys.contains(key.lowercased()) ? key.lowercased() : nil
}

// Work with complete assignments: a quoted .env value can span several physical lines.
func dotenvRecords(_ contents: String) throws -> [(text: String, key: String?)] {
    let characters = Array(contents.hasPrefix("\u{feff}") ? String(contents.dropFirst()) : contents)
    var records: [(text: String, key: String?)] = []
    var cursor = 0
    func isHorizontalWhitespace(_ character: Character) -> Bool { character == " " || character == "\t" }
    func isKeyCharacter(_ character: Character) -> Bool { character.isASCII && (character.isLetter || character.isNumber || character == "_") }
    while cursor < characters.count {
        let start = cursor
        while cursor < characters.count, isHorizontalWhitespace(characters[cursor]) { cursor += 1 }
        if cursor == characters.count || characters[cursor].isNewline || characters[cursor] == "#" {
            while cursor < characters.count, !characters[cursor].isNewline { cursor += 1 }
            if cursor < characters.count { cursor += 1 }
            records.append((String(characters[start..<cursor]), nil))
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
            while cursor < characters.count, isHorizontalWhitespace(characters[cursor]) { cursor += 1 }
            guard cursor == characters.count || characters[cursor].isNewline || characters[cursor] == "#" else {
                throw configurationError("现有 .env 的 \(key) 引号后包含无法安全解析的内容，未进行修改。")
            }
            while cursor < characters.count, !characters[cursor].isNewline { cursor += 1 }
        } else {
            var inComment = false
            var escaped = false
            while cursor < characters.count, !characters[cursor].isNewline {
                let character = characters[cursor]
                if !inComment {
                    if escaped { escaped = false }
                    else if character == "\\" { escaped = true }
                    else if character == "#" { inComment = true }
                    else if character == "\"" || character == "'" {
                        throw configurationError("现有 .env 的 \(key) 使用不支持的混合引号，未进行修改。请将整个值放在一对引号内。")
                    }
                }
                cursor += 1
            }
            guard !escaped else { throw configurationError("现有 .env 的 \(key) 使用不支持的续行，未进行修改。") }
        }
        if cursor < characters.count { cursor += 1 }
        records.append((String(characters[start..<cursor]), key))
    }
    return records
}

func proxyVariables(_ configuration: ProxyConfiguration) -> [(String, String)] {
    let proxy = "http://\(proxyEndpoint(for: configuration))"
    let bypass = environmentBypassList(from: configuration.bypass)
    return ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"].map { ($0, proxy) }
        + [("NO_PROXY", bypass), ("no_proxy", bypass)]
}

func updatedCodexEnvironmentContents(existingContents: String, configuration: ProxyConfiguration) throws -> (contents: String, removedCount: Int) {
    let configuration = try checkedProxyConfiguration(configuration)
    guard !existingContents.unicodeScalars.contains(where: { $0.value == 0 }) else { throw configurationError("现有 .env 包含 NUL 字符，未进行修改。") }
    var removedCount = 0
    var retained = try dotenvRecords(existingContents).filter { record in
        if record.text.trimmingCharacters(in: .whitespacesAndNewlines) == codexEnvironmentManagedMarker { return false }
        if let key = record.key, proxyEnvironmentKeys.contains(key.lowercased()) { removedCount += 1; return false }
        return true
    }.map(\.text)
    while retained.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { retained.removeLast() }
    var result = retained.joined()
    if !result.isEmpty {
        if result.last?.isNewline != true { result += "\n" }
        result += "\n"
    }
    result += codexEnvironmentManagedMarker + "\n"
    for (key, value) in proxyVariables(configuration) {
        result += "\(key)=\(dotenvQuoted(value))\n"
    }
    if existingContents.hasPrefix("\u{feff}") { result = "\u{feff}" + result }
    return (result, removedCount)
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

// Scan complete TOML statements so table-looking text inside multiline strings or arrays is never treated as a table.
private func tomlStatements(_ contents: String) -> [String]? {
    enum Quote { case basic, literal, multilineBasic, multilineLiteral }
    let characters = Array(contents.hasPrefix("\u{feff}") ? String(contents.dropFirst()) : contents)
    var statements: [String] = []
    var statement = ""
    var quote: Quote?
    var delimiters: [Character] = []
    var cursor = 0
    while cursor < characters.count {
        let character = characters[cursor]
        if character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\t" && $0 != "\n" && $0 != "\r" }) { return nil }
        let triple = cursor + 2 < characters.count && characters[cursor + 1] == character && characters[cursor + 2] == character
        if let currentQuote = quote {
            if (currentQuote == .basic || currentQuote == .literal), character.isNewline { return nil }
            statement.append(character)
            if (currentQuote == .basic || currentQuote == .multilineBasic), character == "\\" {
                cursor += 1
                guard cursor < characters.count else { return nil }
                statement.append(characters[cursor])
            } else if (currentQuote == .basic && character == "\"") || (currentQuote == .literal && character == "'") {
                quote = nil
            } else if triple && ((currentQuote == .multilineBasic && character == "\"") || (currentQuote == .multilineLiteral && character == "'")) {
                statement.append(character); statement.append(character)
                cursor += 2
                quote = nil
            }
        } else if character == "#" {
            while cursor < characters.count, !characters[cursor].isNewline { cursor += 1 }
            continue
        } else if character == "\"" || character == "'" {
            quote = character == "\"" ? (triple ? .multilineBasic : .basic) : (triple ? .multilineLiteral : .literal)
            statement.append(character)
            if triple { statement.append(character); statement.append(character); cursor += 2 }
        } else if character == "[" || character == "{" {
            delimiters.append(character)
            statement.append(character)
        } else if character == "]" || character == "}" {
            guard delimiters.popLast() == (character == "]" ? "[" : "{") else { return nil }
            statement.append(character)
        } else if character.isNewline && delimiters.isEmpty {
            let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { statements.append(trimmed) }
            statement = ""
        } else {
            statement.append(character)
        }
        cursor += 1
    }
    guard quote == nil, delimiters.isEmpty else { return nil }
    let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { statements.append(trimmed) }
    return statements
}

func simpleTOMLString(from value: Substring) -> String? {
    let trimmed = value.trimmingCharacters(in: .whitespaces)
    guard let quote = trimmed.first, quote == "\"" || quote == "'", !trimmed.hasPrefix("\"\"\"") && !trimmed.hasPrefix("'''") else { return nil }
    var result = ""
    var cursor = trimmed.index(after: trimmed.startIndex)
    while cursor < trimmed.endIndex {
        let character = trimmed[cursor]
        cursor = trimmed.index(after: cursor)
        if character == quote { return cursor == trimmed.endIndex ? result : nil }
        guard !character.isNewline, !character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0 != "\t" }) else { return nil }
        if quote == "\"", character == "\\" {
            guard cursor < trimmed.endIndex else { return nil }
            let escaped = trimmed[cursor]
            cursor = trimmed.index(after: cursor)
            switch escaped {
            case "\"", "\\": result.append(escaped)
            case "b": result.append("\u{8}")
            case "f": result.append("\u{c}")
            case "n": result.append("\n")
            case "r": result.append("\r")
            case "t": result.append("\t")
            case "u", "U":
                let length = escaped == "u" ? 4 : 8
                guard let end = trimmed.index(cursor, offsetBy: length, limitedBy: trimmed.endIndex) else { return nil }
                let digits = trimmed[cursor..<end]
                guard digits.allSatisfy({ $0.isASCII && $0.isHexDigit }), let integer = UInt32(digits, radix: 16), let scalar = UnicodeScalar(integer) else { return nil }
                result.unicodeScalars.append(scalar)
                cursor = end
            default: return nil
            }
        } else { result.append(character) }
    }
    return nil
}

private func tomlKeyPath(_ value: String) -> [String]? {
    var parts: [String] = []
    var part = ""
    var quote: Character?
    var escaped = false
    for character in value {
        if let currentQuote = quote {
            part.append(character)
            if escaped { escaped = false }
            else if currentQuote == "\"", character == "\\" { escaped = true }
            else if character == currentQuote { quote = nil }
        } else if character == "\"" || character == "'" { quote = character; part.append(character) }
        else if character == "." { parts.append(part.trimmingCharacters(in: .whitespaces)); part = "" }
        else { part.append(character) }
    }
    guard quote == nil else { return nil }
    parts.append(part.trimmingCharacters(in: .whitespaces))
    return parts.reduce(into: Optional<[String]>([])) { result, rawPart in
        guard result != nil else { return }
        if let decoded = simpleTOMLString(from: rawPart[...]) { result?.append(decoded) }
        else if !rawPart.isEmpty && rawPart.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) { result?.append(rawPart) }
        else { result = nil }
    }
}

private func tomlAssignment(_ statement: String) -> (key: [String], value: String)? {
    var quote: Character?
    var escaped = false
    for index in statement.indices {
        let character = statement[index]
        if let currentQuote = quote {
            if escaped { escaped = false }
            else if currentQuote == "\"", character == "\\" { escaped = true }
            else if character == currentQuote { quote = nil }
        } else if character == "\"" || character == "'" { quote = character }
        else if character == "=" {
            guard let key = tomlKeyPath(String(statement[..<index])) else { return nil }
            let value = statement[statement.index(after: index)...].trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : (key, value)
        }
    }
    return nil
}

private func tomlValueHasSupportedShape(_ value: String) -> Bool {
    if value.hasPrefix("\"\"\"") { return value.count >= 6 && value.hasSuffix("\"\"\"") }
    if value.hasPrefix("'''") { return value.count >= 6 && value.hasSuffix("'''") }
    if value.hasPrefix("\"") || value.hasPrefix("'") { return simpleTOMLString(from: value[...]) != nil }
    if value.hasPrefix("[") { return value.hasSuffix("]") }
    if value.hasPrefix("{") { return value.hasSuffix("}") }
    if value == "true" || value == "false" { return true }
    // Unknown bare values are invalid TOML. Collections were balanced by the statement scanner.
    let scalarPatterns = [
        #"^[+-]?(?:0|[1-9](?:_?[0-9])*)$"#,
        #"^0x[0-9A-Fa-f](?:_?[0-9A-Fa-f])*$"#,
        #"^0o[0-7](?:_?[0-7])*$"#,
        #"^0b[01](?:_?[01])*$"#,
        #"^[+-]?(?:(?:0|[1-9](?:_?[0-9])*)\.[0-9](?:_?[0-9])*(?:[eE][+-]?[0-9](?:_?[0-9])*)?|(?:0|[1-9](?:_?[0-9])*)[eE][+-]?[0-9](?:_?[0-9])*|inf|nan)$"#,
        #"^[0-9]{4}-[0-9]{2}-[0-9]{2}(?:[Tt ][0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:[Zz]|[+-][0-9]{2}:[0-9]{2})?)?$"#,
        #"^[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?$"#
    ]
    return scalarPatterns.contains { value.range(of: $0, options: .regularExpression) != nil }
}

struct ProviderEndpoint: Equatable {
    let name: String
    let url: String
}

func providerEndpoint(in contents: String) -> ProviderEndpoint? {
    guard contents.utf8.count <= maximumConfigurationBytes, let statements = tomlStatements(contents) else { return nil }
    var currentTable: [String] = []
    var firstProvider: String?
    var active: String?
    var candidate: ProviderEndpoint?
    var seenBaseURL = false
    var explicitTables = Set<[String]>()
    for statement in statements {
        if statement.hasPrefix("[") {
            let arrayTable = statement.hasPrefix("[[")
            let count = arrayTable ? 2 : 1
            guard statement.hasSuffix(arrayTable ? "]]" : "]"), let table = tomlKeyPath(String(statement.dropFirst(count).dropLast(count))) else { return nil }
            if !arrayTable, !explicitTables.insert(table).inserted { return nil }
            currentTable = table
            // model_providers must be an ordinary table, never an array of tables.
            if table.first == "model_providers", arrayTable { return nil }
            if table.count >= 2, table[0] == "model_providers", firstProvider == nil { firstProvider = table[1] }
            continue
        }
        guard let assignment = tomlAssignment(statement), tomlValueHasSupportedShape(assignment.value) else { return nil }
        if currentTable.isEmpty, assignment.key == ["model_provider"] {
            guard active == nil, let name = simpleTOMLString(from: assignment.value[...]), !name.isEmpty else { return nil }
            active = name
        }
        guard currentTable.count == 2, currentTable.first == "model_providers", currentTable[1] == (active ?? firstProvider),
              assignment.key == ["base_url"] else { continue }
        guard !seenBaseURL else { return nil }
        seenBaseURL = true
        guard let value = simpleTOMLString(from: assignment.value[...]), value.count <= 2_048,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              let components = URLComponents(string: value), let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.host?.isEmpty == false, components.user == nil, components.password == nil, components.fragment == nil,
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        candidate = ProviderEndpoint(name: currentTable[1], url: value)
    }
    return candidate
}

func readRegularConfigurationFile(_ url: URL) throws -> Data {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular else { throw configurationError("\(url.lastPathComponent) 不是普通文件，未进行读取或修改。") }
    guard let size = attributes[.size] as? NSNumber, size.intValue <= maximumConfigurationBytes else { throw configurationError("\(url.lastPathComponent) 超过 1 MiB，未进行读取或修改。") }
    let data = try Data(contentsOf: url)
    guard data.count <= maximumConfigurationBytes else { throw configurationError("配置文件大小发生变化，请重试。") }
    return data
}

func loadProviderEndpoint(homeURL: URL) -> ProviderEndpoint? {
    let configURL = homeURL.appendingPathComponent("config.toml", isDirectory: false).resolvingSymlinksInPath()
    guard let data = try? readRegularConfigurationFile(configURL), let contents = String(data: data, encoding: .utf8) else { return nil }
    return providerEndpoint(in: contents)
}

func loadProviderEndpoint() -> ProviderEndpoint? {
    guard let homeURL = try? codexHomeURL() else { return nil }
    return loadProviderEndpoint(homeURL: homeURL)
}

func secureAtomicWrite(_ data: Data, to destinationURL: URL, expectedContents: Data?) throws {
    let temporaryURL = destinationURL.deletingLastPathComponent().appendingPathComponent(".\(destinationURL.lastPathComponent).chatgpt-proxy-\(UUID().uuidString)")
    let descriptor = temporaryURL.path.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600) }
    guard descriptor >= 0 else { throw configurationError("无法创建安全临时文件：\(temporaryURL.lastPathComponent)") }
    defer { try? FileManager.default.removeItem(at: temporaryURL) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do { try handle.write(contentsOf: data); try handle.synchronize(); try handle.close() }
    catch { try? handle.close(); throw error }
    if let expectedContents {
        guard try readRegularConfigurationFile(destinationURL) == expectedContents else { throw configurationError("写入前检测到文件已被其他程序修改，请重新点击更新。") }
    }
    let renameResult = temporaryURL.path.withCString { sourcePath in
        destinationURL.path.withCString { destinationPath in
            if expectedContents == nil { return Darwin.renameatx_np(AT_FDCWD, sourcePath, AT_FDCWD, destinationPath, UInt32(RENAME_EXCL)) }
            return Darwin.rename(sourcePath, destinationPath)
        }
    }
    guard renameResult == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "无法安全替换 \(destinationURL.lastPathComponent)：\(String(cString: strerror(errno)))"])
    }
}

func updateCodexEnvironment(configuration: ProxyConfiguration, homeURL: URL) throws -> CodexEnvironmentUpdateResult {
    let configuration = try checkedProxyConfiguration(configuration)
    let fileManager = FileManager.default
    try fileManager.createDirectory(at: homeURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let environmentURL = homeURL.appendingPathComponent(".env", isDirectory: false)
    let backupURL = homeURL.appendingPathComponent(".env.chatgpt-proxy.bak", isDirectory: false)
    let isSymbolicLink = (try? fileManager.attributesOfItem(atPath: environmentURL.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    let writableEnvironmentURL = isSymbolicLink ? environmentURL.resolvingSymlinksInPath() : environmentURL
    if isSymbolicLink, !fileManager.fileExists(atPath: writableEnvironmentURL.path) { throw configurationError(".env 是目标不存在的符号链接，未进行修改。") }
    let existingData = fileManager.fileExists(atPath: writableEnvironmentURL.path) ? try readRegularConfigurationFile(writableEnvironmentURL) : nil
    let existingContents: String
    if let existingData {
        guard let decoded = String(data: existingData, encoding: .utf8) else { throw configurationError("现有 .env 不是 UTF-8 文本，未进行修改。") }
        existingContents = decoded
    } else { existingContents = "" }
    // Parse before writing the backup or the destination so malformed input leaves both untouched.
    let updated = try updatedCodexEnvironmentContents(existingContents: existingContents, configuration: configuration)
    let updatedData = Data(updated.contents.utf8)
    guard updatedData.count <= maximumConfigurationBytes else {
        throw configurationError("更新后的 .env 将超过 1 MiB，请缩短跳过代理列表。原文件和备份均未修改。")
    }
    if existingData == updatedData {
        return CodexEnvironmentUpdateResult(path: environmentURL.path, backupPath: nil, removedProxyEntryCount: 0, didChange: false)
    }
    var backupPath: String?
    if let existingData, !existingData.isEmpty {
        let backupExists = (try? fileManager.attributesOfItem(atPath: backupURL.path)) != nil
        let previousBackup = backupExists ? try readRegularConfigurationFile(backupURL) : nil
        try secureAtomicWrite(existingData, to: backupURL, expectedContents: previousBackup)
        backupPath = backupURL.path
    }
    try secureAtomicWrite(updatedData, to: writableEnvironmentURL, expectedContents: existingData)
    return CodexEnvironmentUpdateResult(path: environmentURL.path, backupPath: backupPath, removedProxyEntryCount: updated.removedCount)
}

func updateCodexEnvironment(configuration: ProxyConfiguration) throws -> CodexEnvironmentUpdateResult {
    try updateCodexEnvironment(configuration: configuration, homeURL: codexHomeURL())
}
