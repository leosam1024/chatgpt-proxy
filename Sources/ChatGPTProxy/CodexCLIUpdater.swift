import Foundation
import Combine

@MainActor
final class CodexCLIUpdater: ObservableObject {
    @Published private(set) var latestVersion: String?
    @Published private(set) var message = ""
    @Published private(set) var failed = false
    @Published private(set) var busy = false
    @Published private(set) var updating = false
    @Published private(set) var installations: [CodexCLIInstallation] = []
    @Published private(set) var versions: [String: String] = [:]
    @Published private(set) var zshPath: String?
    @Published private(set) var zshWrapped = false
    @Published private var userSelection: String?
    private(set) var effectivePath: String?
    private var checkedAt: Date?

    private var installation: CodexCLIInstallation? {
        installations.first { $0.executable.path == userSelection } ?? installations.first
    }

    var selectedPath: String { installation?.executable.path ?? "" }
    private var currentVersion: String? { versions[selectedPath] }

    func select(_ path: String) {
        guard !busy, path != selectedPath, let selected = installations.first(where: { $0.executable.path == path }) else { return }
        userSelection = path
        failed = false
        latestVersion = nil
        busy = true
        Task { await checkSelected(selected) }
    }

    var source: String { installation?.source.rawValue ?? "" }
    var path: String? { installation?.executable.path }
    var canUpdate: Bool {
        guard let installation, installation.canManage,
              let current = currentVersion.flatMap(CodexCLIInstallation.stableVersion),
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
        latestVersion = nil
        message = "正在读取版本…"
        Task {
            let scan = await CodexCLIInstallation.scan()
            installations = scan.items
            zshPath = scan.zshPath
            zshWrapped = scan.wrapped
            effectivePath = scan.appPath
            versions.removeAll()
            guard let installation else {
                message = "未找到 Codex CLI，安装后请点「刷新」。"
                checkedAt = Date()
                busy = false
                return
            }
            versions = await CodexCLIInstallation.readVersions(installations)
            await checkSelected(installation)
        }
    }

    private func checkSelected(_ item: CodexCLIInstallation) async {
        defer { busy = false }
        checkedAt = Date()
        guard item.canManage else {
            if item.source == .bundled {
                message = installations.allSatisfy { $0.source == .bundled } ? "仅检测到内置版，随客户端更新。" : "内置版随客户端更新。"
            } else { message = "来源未知，请通过原渠道更新。" }
            return
        }
        guard let currentVersion, currentVersion != CodexCLIInstallation.unreadableVersion else {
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
            if let error = error as? CodexCLIError { message = error.message }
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
                let updated = try await installation.update(to: latestVersion)
                if let index = installations.firstIndex(of: installation) { installations[index] = updated.installation }
                versions[installation.executable.path] = updated.version
                message = "更新完成。"
            } catch {
                failed = true
                versions[installation.executable.path] = (try? await installation.version()) ?? CodexCLIInstallation.unreadableVersion
                self.latestVersion = nil
                checkedAt = nil
                message = (error as? CodexCLIError)?.message ?? "更新失败，请检查 \(source) 的网络、安装路径和写入权限后重试。"
            }
        }
    }
}
