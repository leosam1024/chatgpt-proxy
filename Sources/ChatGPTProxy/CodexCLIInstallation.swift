import Foundation

struct CodexCLIInstallation: Equatable, Sendable {
    enum Source: String, Sendable { case npm, brew = "Homebrew", standalone = "官方独立版", bundled = "客户端内置", unknown = "未知来源" }
    let executable: URL
    let target: URL
    let source: Source
    var canManage: Bool { source != .bundled && source != .unknown }

    private var bin: URL { executable.deletingLastPathComponent() }
    private var prefix: URL { bin.deletingLastPathComponent() }

    static func discoverAll(preferredDirectory: String? = nil) -> [Self] {
        let searchPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let home = NSHomeDirectory()
        let directories = searchPath.split(separator: ":").map(String.init) +
            ["\(home)/.local/bin", "\(home)/.codex/bin", "\(home)/.npm-global/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let apps = ["/Applications/ChatGPT.app/Contents/Resources", "/Applications/Codex.app/Contents/Resources"].flatMap { [$0, $0 + "/codex-cli/CodexCLI.app/Contents/MacOS"] }
        let managerRoots = ["\(home)/.nvm/versions/node", "\(home)/.fnm/node-versions", "\(home)/.local/share/fnm/node-versions"]
        var managerBins: [String] = []
        for root in managerRoots {
            let children = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            for child in children.sorted() {
                managerBins += ["\(root)/\(child)/bin", "\(root)/\(child)/installation/bin"]
            }
        }
        return discoverAll(in: (preferredDirectory.map { [$0] } ?? []) + directories + managerBins + apps)
    }

    static func discover(in directories: [String]) -> Self? { discoverAll(in: directories).first }

    static func discoverAll(in directories: [String]) -> [Self] {
        var results: [Self] = []
        var seen = Set<String>()
        var targetIndices: [String: Int] = [:]
        for directory in directories where directory.hasPrefix("/") && seen.insert(directory).inserted {
            let bin = URL(fileURLWithPath: directory, isDirectory: true)
            let executable = bin.appendingPathComponent("codex", isDirectory: false)
            guard FileManager.default.isExecutableFile(atPath: executable.path) else { continue }
            let target = executable.resolvingSymlinksInPath()
            guard (try? target.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }

            let prefix = bin.deletingLastPathComponent().resolvingSymlinksInPath().path
            let source: Source
            if target.path.contains(".app/Contents/") {
                source = .bundled
            } else if bin.lastPathComponent == "bin", target.path == prefix + "/lib/node_modules/@openai/codex/bin/codex.js" {
                source = .npm
            } else if bin.lastPathComponent == "bin", target.path.hasPrefix(prefix + "/Caskroom/codex/"), target.lastPathComponent == "codex" {
                source = .brew
            } else if target.path.contains("/packages/standalone/") && target.lastPathComponent == "codex" {
                source = .standalone
            } else {
                source = .unknown
            }
            let item = Self(executable: executable, target: target, source: source)
            // A PATH alias can precede the manager's bin directory. Preserve its priority, not the unknown source.
            if let index = targetIndices[target.path] {
                if results[index].source == .unknown && source != .unknown { results[index] = item }
            } else {
                targetIndices[target.path] = results.count
                results.append(item)
            }
        }
        return results
    }

    static func parseZshOutput(_ output: String) -> (path: String?, wrapped: Bool) {
        let lines = output.components(separatedBy: "\n")
        let marker = "__CHATGPT_PROXY_CODEX__"
        guard let index = lines.lastIndex(of: marker), index + 2 < lines.count else { return (nil, false) }
        let path = lines[index + 2]
        return (path.hasPrefix("/") ? path : nil, lines[index + 1] == "wrapped")
    }

    static let zshScript = #"""
        kind=$(builtin whence -w 'codex' 2>/dev/null || :)
        case "$kind" in *:\ function|*:\ alias) kind=wrapped ;; *) kind=plain ;; esac
        codex_bin=$(builtin whence -p 'codex' 2>/dev/null || :)
        builtin printf '\n__CHATGPT_PROXY_CODEX__\n%s\n%s\n' "$kind" "$codex_bin"
        """#

    static func zshCommand() async -> (path: String?, wrapped: Bool) {
        guard let data = try? await runCheckedCommand(executableURL: URL(fileURLWithPath: "/bin/zsh"), arguments: ["-lic", zshScript], timeout: 3) else { return (nil, false) }
        return parseZshOutput(String(decoding: data, as: UTF8.self))
    }

    static func matchingPath(_ path: String?, in installations: [Self]) -> String? {
        guard let path, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        return installations.first { $0.target == target }?.executable.path
    }

    static func scan() async -> (items: [Self], zshPath: String?, wrapped: Bool, appPath: String?) {
        let zsh = await zshCommand()
        let directory = zsh.path.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }
        let items = discoverAll(preferredDirectory: directory)
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let appCLI = discover(in: paths)
        return (items, matchingPath(zsh.path, in: items), zsh.wrapped, matchingPath(appCLI?.executable.path, in: items))
    }

    static let unreadableVersion = "无法读取"

    static func readVersions(_ items: [Self]) async -> [String: String] {
        await withTaskGroup(of: (String, String).self) { group in
            var pending = items.makeIterator()
            func startNext() {
                guard let item = pending.next() else { return }
                group.addTask { (item.executable.path, (try? await item.version()) ?? unreadableVersion) }
            }
            // Multiple Node versions can each have a separate CLI installation.
            for _ in 0..<3 { startNext() }
            var versions: [String: String] = [:]
            while let (path, version) = await group.next() {
                versions[path] = version
                startNext()
            }
            return versions
        }
    }

    static func stableVersion(_ value: String) -> [Int]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ Int($0) != nil && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
        return parts.compactMap { Int($0) }
    }

    private var commandPath: String {
        "PATH=\(bin.path):/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
    }

    func version() async throws -> String {
        guard executable.resolvingSymlinksInPath() == target else { throw CodexCLIError("安装路径已变化，请刷新。") }
        let output = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: [commandPath, executable.path, "--version"], timeout: 3)
        let fields = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, fields[0] == "codex-cli" else { throw CodexCLIError("无法识别 codex --version 的输出。") }
        return String(fields[1])
    }

    func latest() async throws -> String {
        let brew = source == .brew
        let url = brew ? "https://formulae.brew.sh/api/cask/codex.json" : "https://registry.npmjs.org/-/package/@openai%2fcodex/dist-tags"
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = TimeInterval(httpProbeTimeoutSeconds)
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.metadata(for: URLRequest(url: URL(string: url)!))
        guard response.statusCode == 200 else {
            throw CodexCLIError("稳定版查询返回 HTTP \(response.statusCode)，请稍后刷新。")
        }
        guard let metadata = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = metadata[brew ? "version" : "latest"] as? String,
              Self.stableVersion(value) != nil else { throw CodexCLIError("无法获取稳定版信息，请稍后刷新。") }
        return value
    }

    func update(to requested: String) async throws -> (installation: Self, version: String) {
        guard let expected = Self.stableVersion(requested),
              Self.discover(in: [bin.path]) == self else { throw CodexCLIError("安装来源或版本已变化，请刷新。") }
        let before = try await version()
        guard let current = Self.stableVersion(before) else { throw CodexCLIError("当前不是稳定版，请手动选择更新通道。") }
        guard current.lexicographicallyPrecedes(expected) else { return (self, before) }
        let arguments: [String]
        switch source {
        case .npm:
            arguments = [bin.appendingPathComponent("npm").path, "install", "--global", "--prefix", prefix.path,
                         "--include=optional", "--no-fund", "--no-audit", "@openai/codex@\(requested)"]
        case .brew:
            arguments = [bin.appendingPathComponent("brew").path, "upgrade", "--cask", "codex"]
        case .bundled, .unknown:
            throw CodexCLIError("此安装来源只读，请通过原安装渠道更新。")
        case .standalone:
            let home = target.path.components(separatedBy: "/packages/standalone/")[0]
            arguments = ["CODEX_NON_INTERACTIVE=1", "CODEX_HOME=\(home)", "CODEX_INSTALL_DIR=\(bin.path)", executable.path, "update"]
        }
        _ = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/usr/bin/env"),
                                        arguments: [commandPath] + arguments, timeout: 300, requireCompleteOutput: false)
        guard let updated = Self.discover(in: [bin.path]), updated.source == source else {
            throw CodexCLIError("更新后未找到原安装来源，请刷新检查。")
        }
        let installed = try await updated.version()
        guard let actual = Self.stableVersion(installed), !actual.lexicographicallyPrecedes(expected) else {
            throw CodexCLIError("更新后仍为 \(installed)，请检查安装路径和软件源。")
        }
        return (updated, installed)
    }
}

struct CodexCLIError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
