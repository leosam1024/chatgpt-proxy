import Foundation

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
    var hasRedactedQuery = false
    var supportsWebSockets = false
}

func providerEndpoint(in contents: String) -> ProviderEndpoint? {
    guard contents.utf8.count <= proxySettingsMaximumSize, let statements = tomlStatements(contents) else { return nil }
    var currentTable: [String] = []
    var firstProvider: String?
    var active: String?
    var candidate: ProviderEndpoint?
    var supportsWebSockets: Bool?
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
        guard currentTable.count == 2, currentTable.first == "model_providers", currentTable[1] == (active ?? firstProvider) else { continue }
        if assignment.key == ["supports_websockets"] {
            guard supportsWebSockets == nil, let enabled = Bool(assignment.value) else { return nil }
            supportsWebSockets = enabled
            continue
        }
        guard assignment.key == ["base_url"] else { continue }
        guard !seenBaseURL else { return nil }
        seenBaseURL = true
        guard let value = simpleTOMLString(from: assignment.value[...]), value.count <= 2_048,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              var components = URLComponents(string: value), let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.host?.isEmpty == false, components.user == nil, components.password == nil, components.fragment == nil,
              components.hasValidServicePort else { return nil }
        let hasRedactedQuery = components.query != nil
        components.query = nil
        guard let safeURL = components.string else { return nil }
        candidate = ProviderEndpoint(name: currentTable[1], url: safeURL, hasRedactedQuery: hasRedactedQuery)
    }
    candidate?.supportsWebSockets = supportsWebSockets ?? false
    return candidate
}

func loadProviderEndpoint(homeURL: URL) -> ProviderEndpoint? {
    let configURL = homeURL.appendingPathComponent("config.toml", isDirectory: false).resolvingSymlinksInPath()
    guard let data = try? readProxySettingsData(configURL), let contents = configurationText(data) else { return nil }
    return providerEndpoint(in: contents)
}

func loadProviderEndpoint() -> ProviderEndpoint? {
    guard let homeURL = try? codexHomeURL() else { return nil }
    return loadProviderEndpoint(homeURL: homeURL)
}
