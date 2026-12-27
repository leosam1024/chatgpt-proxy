import Darwin
import Foundation
import Security

enum ClashVergeConfigurationError: LocalizedError {
    case missing, unsupported, unsupportedController, changed, running, random

    var errorDescription: String? {
        switch self {
        case .missing: return "未找到 Clash Verge Rev 的 config.yaml 和 verge.yaml，请先安装并启动一次 Clash Verge。"
        case .unsupported: return "Clash Verge 配置格式无法安全处理，请在 Clash Verge 中设置控制接口后重试。"
        case .unsupportedController: return "已有控制地址不是受支持的本机 HTTP 接口，未修改。请在 Clash Verge 中确认控制地址和端口。"
        case .changed: return "Clash Verge 配置已变化，请重新读取。"
        case .running: return "请先从 Clash Verge 菜单完全退出，再重新读取并启用；不会自动中断当前代理连接。"
        case .random: return "无法生成安全随机 Secret，未修改配置。"
        }
    }
}

// Only edit the top-level scalar settings emitted by Verge, preserving subscriptions and all other YAML text.
struct VergeScalarDocument {
    private var lines: [String]
    private let prefix: String
    private let newline: String
    private let hasFinalNewline: Bool

    init(_ data: Data) throws {
        guard var text = configurationText(data), !text.contains("\0") else {
            throw ClashVergeConfigurationError.unsupported
        }
        prefix = text.hasPrefix("\u{feff}") ? "\u{feff}" : ""
        if !prefix.isEmpty { text.removeFirst() }
        newline = text.contains("\r\n") ? "\r\n" : "\n"
        hasFinalNewline = text.hasSuffix(newline)
        lines = text.components(separatedBy: newline)
        if lines.last == "" { lines.removeLast() }
        var hasTopLevelKey = false
        var acceptsSequence = false
        for line in lines {
            guard !line.contains(where: \.isNewline) else { throw ClashVergeConfigurationError.unsupported }
            let content = line.drop(while: \.isWhitespace)
            if content.isEmpty || content.first == "#" { continue }
            if content.startIndex != line.startIndex {
                // An indented root is not a child: appending our own keys would corrupt its mapping.
                guard hasTopLevelKey else { throw ClashVergeConfigurationError.unsupported }
                continue
            }
            if let key = line.range(of: "^[a-zA-Z0-9_-]+:", options: .regularExpression) {
                hasTopLevelKey = true
                let value = line[key.upperBound...].trimmingCharacters(in: .whitespaces)
                acceptsSequence = value.isEmpty || value.hasPrefix("#")
            } else if !line.hasPrefix("- ") || !acceptsSequence {
                throw ClashVergeConfigurationError.unsupported
            }
        }
    }

    private func indices(_ key: String) throws -> [Int] {
        let matches = lines.indices.filter { lines[$0].hasPrefix(key + ":") }
        guard matches.count <= 1 else { throw ClashVergeConfigurationError.unsupported }
        return matches
    }

    func scalar(_ key: String) throws -> String? {
        guard let index = try indices(key).first else { return nil }
        for line in lines.dropFirst(index + 1) {
            let content = line.trimmingCharacters(in: .whitespaces)
            if content.isEmpty || content.hasPrefix("#") { continue }
            guard line.first?.isWhitespace != true, !line.hasPrefix("- ") else { throw ClashVergeConfigurationError.unsupported }
            break
        }
        let raw = String(lines[index].dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
        if raw.isEmpty || raw.hasPrefix("#") || raw == "null" || raw == "~" { return nil }
        if raw.hasPrefix("\"") {
            var escaped = false
            for i in raw.indices.dropFirst() {
                let c = raw[i]
                if c == "\"", !escaped {
                    let tail = raw[raw.index(after: i)...].trimmingCharacters(in: .whitespaces)
                    guard tail.isEmpty || tail.hasPrefix("#"),
                          let value = try? JSONDecoder().decode(String.self, from: Data(raw[...i].utf8)) else {
                        throw ClashVergeConfigurationError.unsupported
                    }
                    return value
                }
                escaped = c == "\\" && !escaped
            }
            throw ClashVergeConfigurationError.unsupported
        }
        if raw.hasPrefix("'") {
            var value = ""
            var cursor = raw.index(after: raw.startIndex)
            while cursor < raw.endIndex {
                let c = raw[cursor]
                cursor = raw.index(after: cursor)
                if c == "'" {
                    if cursor < raw.endIndex, raw[cursor] == "'" {
                        value.append("'"); cursor = raw.index(after: cursor)
                    } else {
                        let tail = raw[cursor...].trimmingCharacters(in: .whitespaces)
                        guard tail.isEmpty || tail.hasPrefix("#") else { throw ClashVergeConfigurationError.unsupported }
                        return value
                    }
                } else { value.append(c) }
            }
            throw ClashVergeConfigurationError.unsupported
        }
        guard let first = raw.first, !"|>&*!{[".contains(first) else { throw ClashVergeConfigurationError.unsupported }
        let end = raw.range(of: "[ \t]#", options: .regularExpression)?.lowerBound ?? raw.endIndex
        let value = raw[..<end].trimmingCharacters(in: .whitespaces)
        guard !value.contains(": ") else { throw ClashVergeConfigurationError.unsupported }
        return value == "null" || value == "~" ? nil : value
    }

    mutating func set(_ key: String, literal: String) throws {
        if let index = try indices(key).first { lines[index] = key + ": " + literal }
        else { lines.append(key + ": " + literal) }
    }

    var data: Data { Data((prefix + lines.joined(separator: newline) + (hasFinalNewline ? newline : "")).utf8) }
}

struct ClashVergeConfiguration {
    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/io.github.clash-verge-rev.clash-verge-rev", isDirectory: true)
    }

    let directory: URL
    private let clashData: Data
    private let vergeData: Data
    let controller: String?
    private let secret: String
    let needsSetup: Bool

    init(directory: URL = Self.defaultDirectory) throws {
        guard let clashData = try readProxySettingsData(directory.appendingPathComponent("config.yaml")),
              let vergeData = try readProxySettingsData(directory.appendingPathComponent("verge.yaml")) else {
            throw ClashVergeConfigurationError.missing
        }
        let clash = try VergeScalarDocument(clashData)
        let verge = try VergeScalarDocument(vergeData)
        let address = try clash.scalar("external-controller") ?? ""
        let secret = try clash.scalar("secret") ?? ""
        let enabled = try verge.scalar("enable_external_controller")
        guard enabled == nil || enabled == "true" || enabled == "false",
              !secret.contains(where: { $0.isNewline || $0 == "\0" }) else { throw ClashVergeConfigurationError.unsupported }
        self.directory = directory
        self.clashData = clashData
        self.vergeData = vergeData
        let url = "http://" + address
        guard address.isEmpty || launchGuardControllerURL(url) != nil else { throw ClashVergeConfigurationError.unsupportedController }
        controller = address.isEmpty ? nil : url
        self.secret = secret
        needsSetup = enabled != "true" || controller == nil || secret.isEmpty || secret == "set-your-secret"
    }

    func settings(enabled: Bool) throws -> LaunchGuardSettings {
        guard !needsSetup, let controller else { throw ClashVergeConfigurationError.unsupported }
        return LaunchGuardSettings(enabled: enabled, controller: controller, secret: secret)
    }

    func enableLocalController(isVergeRunning: () -> Bool) throws -> ClashVergeConfiguration {
        guard !isVergeRunning() else { throw ClashVergeConfigurationError.running }
        let clashURL = directory.appendingPathComponent("config.yaml")
        let vergeURL = directory.appendingPathComponent("verge.yaml")
        guard try readProxySettingsData(clashURL) == clashData, try readProxySettingsData(vergeURL) == vergeData else {
            throw ClashVergeConfigurationError.changed
        }
        var clash = try VergeScalarDocument(clashData)
        var verge = try VergeScalarDocument(vergeData)
        if controller == nil {
            try clash.set("external-controller", literal: "127.0.0.1:\(availableVergeControllerPort())")
        }
        if secret.isEmpty || secret == "set-your-secret" {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw ClashVergeConfigurationError.random }
            let generated = bytes.map { String(format: "%02x", $0) }.joined()
            try clash.set("secret", literal: "\"\(generated)\"")
        }
        if try verge.scalar("enable_external_controller") != "true" {
            try verge.set("enable_external_controller", literal: "true")
        }
        // A new private backup directory preserves both original files without replacing an older backup.
        let backup = directory.appendingPathComponent("chatgpt-proxy-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try writePrivateConfigurationData(clashData, to: backup.appendingPathComponent("config.yaml"), previous: nil)
        try writePrivateConfigurationData(vergeData, to: backup.appendingPathComponent("verge.yaml"), previous: nil)
        guard !isVergeRunning() else { throw ClashVergeConfigurationError.running }
        try writePrivateConfigurationData(clash.data, to: clashURL, previous: clashData)
        do { try writePrivateConfigurationData(verge.data, to: vergeURL, previous: vergeData) }
        catch {
            // Restore only our own write; never overwrite a concurrent Verge change.
            try writePrivateConfigurationData(clashData, to: clashURL, previous: clash.data)
            throw error
        }
        return try ClashVergeConfiguration(directory: directory)
    }
}

private func availableVergeControllerPort() throws -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw ProxySettingsFileError.system(errno) }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    func bindPort(_ port: UInt16) -> Int32 {
        address.sin_port = port.bigEndian
        return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    }
    if bindPort(9097) != 0 {
        guard errno == EADDRINUSE, bindPort(0) == 0 else { throw ProxySettingsFileError.system(errno) }
    }
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    guard withUnsafeMutablePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }) == 0 else { throw ProxySettingsFileError.system(errno) }
    return UInt16(bigEndian: address.sin_port)
}
