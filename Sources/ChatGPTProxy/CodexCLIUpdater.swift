import Foundation
import Combine

struct CodexCLIInstallation: Equatable, Sendable {
    enum Source: String, Sendable { case npm, brew = "Homebrew", standalone = "官方独立版", bundled = "客户端内置", unknown = "未知来源" }
    let executable: URL
    let target: URL
    let source: Source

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
        var targets = Set<String>()
        for directory in directories where directory.hasPrefix("/") && seen.insert(directory).inserted {
            let bin = URL(fileURLWithPath: directory, isDirectory: true)
            let executable = bin.appendingPathComponent("codex", isDirectory: false)
            guard FileManager.default.isExecutableFile(atPath: executable.path) else { continue }
            let target = executable.resolvingSymlinksInPath()
            guard targets.insert(target.path).inserted else { continue }

            let prefix = bin.deletingLastPathComponent().resolvingSymlinksInPath().path
            let source: Source
            if target.path.contains(".app/Contents/") {
                source = .bundled
            } else if target.path == prefix + "/lib/node_modules/@openai/codex/bin/codex.js" {
                source = .npm
            } else if target.path.hasPrefix(prefix + "/Caskroom/codex/") && target.lastPathComponent == "codex" {
                source = .brew
            } else if target.path.contains("/packages/standalone/") && target.lastPathComponent == "codex" {
                source = .standalone
            } else {
                source = .unknown
            }
            results.append(Self(executable: executable, target: target, source: source))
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
        guard let data = try? await runInstallerCommand(executableURL: URL(fileURLWithPath: "/bin/zsh"), arguments: ["-lic", zshScript], timeout: 3) else { return (nil, false) }
        return parseZshOutput(String(decoding: data, as: UTF8.self))
    }

    static func matchingPath(_ path: String?, in installations: [Self]) -> String? {
        guard let path, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        return installations.first { $0.target == target }?.executable.path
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
        let output = try await runInstallerCommand(executableURL: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: [commandPath, executable.path, "--version"], timeout: 3)
        let fields = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, fields[0] == "codex-cli" else { throw CLIError("无法识别 codex --version 的输出。") }
        return String(fields[1])
    }

    func latest() async throws -> String {
        let brew = source == .brew
        let url = brew ? "https://formulae.brew.sh/api/cask/codex.json" : "https://registry.npmjs.org/-/package/@openai%2fcodex/dist-tags"
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = TimeInterval(httpProbeTimeoutSeconds)
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: URL(string: url)!)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard response.statusCode == 200 else {
            throw CLIError("稳定版查询返回 HTTP \(response.statusCode)，请稍后刷新。")
        }
        guard let metadata = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = metadata[brew ? "version" : "latest"] as? String,
              Self.stableVersion(value) != nil else { throw CLIError("无法获取稳定版信息，请稍后刷新。") }
        return value
    }

    func update(to requested: String) async throws -> String {
        guard let expected = Self.stableVersion(requested),
              Self.discover(in: [bin.path]) == self else { throw CLIError("安装来源或版本已变化，请刷新。") }
        let before = try await version()
        guard let current = Self.stableVersion(before) else { throw CLIError("当前不是稳定版，请手动选择更新通道。") }
        guard current.lexicographicallyPrecedes(expected) else { return before }
        let arguments: [String]
        switch source {
        case .npm:
            arguments = [bin.appendingPathComponent("npm").path, "install", "--global", "--prefix", prefix.path,
                         "--include=optional", "--no-fund", "--no-audit", "@openai/codex@\(requested)"]
        case .brew:
            arguments = [bin.appendingPathComponent("brew").path, "upgrade", "--cask", "codex"]
        case .bundled, .unknown:
            throw CLIError("此安装来源只读，请通过原安装渠道更新。")
        case .standalone:
            let home = target.path.components(separatedBy: "/packages/standalone/")[0]
            arguments = ["CODEX_NON_INTERACTIVE=1", "CODEX_HOME=\(home)", "CODEX_INSTALL_DIR=\(bin.path)", executable.path, "update"]
        }
        _ = try await runInstallerCommand(executableURL: URL(fileURLWithPath: "/usr/bin/env"),
                                          arguments: [commandPath] + arguments, timeout: 300)
        guard let updated = Self.discover(in: [bin.path]), updated.source == source else {
            throw CLIError("更新后未找到原安装来源，请刷新检查。")
        }
        let installed = try await updated.version()
        guard let actual = Self.stableVersion(installed), !actual.lexicographicallyPrecedes(expected) else {
            throw CLIError("更新后仍为 \(installed)，请检查安装路径和软件源。")
        }
        return installed
    }
}

private struct CLIError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

@MainActor
final class CodexCLIUpdater: ObservableObject {
    @Published private(set) var currentVersion: String?
    @Published private(set) var latestVersion: String?
    @Published private(set) var message = ""
    @Published private(set) var failed = false
    @Published private(set) var busy = false
    @Published private(set) var updating = false
    @Published private(set) var installations: [CodexCLIInstallation] = []
    @Published private(set) var versions: [String: String] = [:]
    @Published private(set) var zshPath: String?
    @Published private(set) var zshWrapped = false
    @Published private var installation: CodexCLIInstallation?
    private var checkedAt: Date?
    private var userSelection: String?

    var selectedPath: String { installation?.executable.path ?? "" }
    private(set) var effectivePath: String?
    func select(_ path: String) {
        guard !busy, path != selectedPath, let selected = installations.first(where: { $0.executable.path == path }) else { return }
        userSelection = path
        installation = selected
        failed = false
        latestVersion = nil
        busy = true
        Task { await checkSelected(selected) }
    }
    var source: String { installation?.source.rawValue ?? "" }
    var path: String? { installation?.executable.path }
    var canUpdate: Bool {
        guard installation?.source != .bundled, installation?.source != .unknown, let current = currentVersion.flatMap(CodexCLIInstallation.stableVersion),
              let latest = latestVersion.flatMap(CodexCLIInstallation.stableVersion) else { return false }
        return current.lexicographicallyPrecedes(latest)
    }

    func refreshIfNeeded() {
        if let checkedAt, Date().timeIntervalSince(checkedAt) < 300 { return }
        refresh()
    }

    func refresh() {
        guard !busy else { return }
        busy = true
        failed = false
        checkedAt = nil
        currentVersion = nil
        latestVersion = nil
        message = "正在读取版本…"
        Task {
            let zsh = await CodexCLIInstallation.zshCommand()
            let directory = zsh.path.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }
            installations = CodexCLIInstallation.discoverAll(preferredDirectory: directory)
            zshPath = CodexCLIInstallation.matchingPath(zsh.path, in: installations)
            zshWrapped = zsh.wrapped
            let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            let appCLI = CodexCLIInstallation.discover(in: paths)
            effectivePath = CodexCLIInstallation.matchingPath(appCLI?.executable.path, in: installations)
            installation = installations.first(where: { $0.executable.path == userSelection }) ?? installations.first
            versions.removeAll()
            guard let installation else {
                message = "未找到 Codex CLI，安装后请点「刷新」。"
                checkedAt = Date()
                busy = false
                return
            }
            for item in installations {
                versions[item.executable.path] = (try? await item.version()) ?? "无法读取"
            }
            await checkSelected(installation)
        }
    }

    private func checkSelected(_ item: CodexCLIInstallation) async {
        defer { busy = false }
        currentVersion = versions[item.executable.path]
        checkedAt = Date()
        guard item.source != .bundled && item.source != .unknown else {
            if item.source == .bundled {
                message = installations.allSatisfy { $0.source == .bundled } ? "仅检测到内置版，随客户端更新。" : "内置版随客户端更新。"
            } else { message = "来源未知，请通过原渠道更新。" }
            return
        }
        guard currentVersion != "无法读取" else {
            failed = true
            message = "无法读取所选版本，请检查安装路径。"
            return
        }
        message = "正在检查最新稳定版…"
        do {
            latestVersion = try await item.latest()
            checkedAt = Date()
            if canUpdate { message = "可更新至 " + (latestVersion ?? "") }
            else if currentVersion == latestVersion { message = "已是最新版" }
            else { message = "保留当前版本，不降级或切换发布通道。" }
        } catch {
            failed = true
            checkedAt = nil
            if let error = error as? CLIError { message = error.message }
            else if (error as? URLError)?.code == .timedOut { message = "查询稳定版超时（\(httpProbeTimeoutSeconds) 秒），请稍后刷新。" }
            else { message = "无法查询最新版本，请检查网络后刷新。" }
        }
    }

    func update() {
        guard !busy, canUpdate, let installation, let latestVersion else { return }
        busy = true
        updating = true
        failed = false
        message = "正在通过 \(source) 更新，请勿退出 ChatGPT Proxy。"
        Task {
            defer { busy = false; updating = false }
            do {
                currentVersion = try await installation.update(to: latestVersion)
                versions[installation.executable.path] = currentVersion
                installations = CodexCLIInstallation.discoverAll(preferredDirectory: zshPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path })
                self.installation = installations.first { $0.executable == installation.executable }
                message = "更新完成。"
            } catch {
                failed = true
                let remaining = CodexCLIInstallation.discover(in: [installation.executable.deletingLastPathComponent().path])
                self.installation = remaining
                currentVersion = try? await remaining?.version()
                versions[installation.executable.path] = currentVersion ?? "无法读取"
                self.latestVersion = nil
                checkedAt = nil
                message = (error as? CLIError)?.message ?? "更新失败，请检查 \(source) 的网络、安装路径和写入权限后重试。"
            }
        }
    }
}
