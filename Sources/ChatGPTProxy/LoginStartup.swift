import AppKit
import Combine
import Foundation
import ServiceManagement

struct LegacyLoginItem {
    static let label = "com.local.chatgpt-proxy-launcher.login"
    let fileURL: URL
    let appURL: URL

    func isEnabled() throws -> Bool {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return false }
        let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: fileURL), format: nil) as? [String: Any]
        guard value?["Label"] as? String == Self.label,
              let arguments = value?["ProgramArguments"] as? [String],
              arguments == programArguments,
              value?["RunAtLoad"] as? Bool == true else {
            throw NSError(domain: "LoginStartup", code: 1, userInfo: [NSLocalizedDescriptionKey: "登录启动文件与当前应用不匹配，请关闭后重新开启登录启动。"])
        }
        return true
    }

    private var programArguments: [String] {
        ["/usr/bin/open", "-g", "-a", appURL.path, "--args", "--background"]
    }

    func setEnabled(_ enabled: Bool) throws {
        if enabled {
            let data = try PropertyListSerialization.data(fromPropertyList: [
                "Label": Self.label,
                "ProgramArguments": programArguments,
                "RunAtLoad": true,
                "LimitLoadToSessionType": "Aqua"
            ], format: .xml, options: 0)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } else if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}

@MainActor
final class LoginStartup: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var requiresApproval = false
    @Published private(set) var status = ""

    private var legacyItem: LegacyLoginItem {
        LegacyLoginItem(fileURL: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(LegacyLoginItem.label).plist"), appURL: Bundle.main.bundleURL)
    }

    init() { refresh() }

    func refresh() {
        requiresApproval = false
        if #available(macOS 13.0, *) {
            switch SMAppService.mainApp.status {
            case .enabled:
                enabled = true
                status = "登录后自动运行 ChatGPT Proxy"
            case .requiresApproval:
                enabled = true
                requiresApproval = true
                status = "等待系统批准，请在系统设置 → 登录项中允许"
            case .notRegistered, .notFound:
                enabled = false
                status = "开启后，登录 Mac 时只启动 ChatGPT Proxy。"
            @unknown default:
                enabled = false
                status = "无法确认登录启动状态"
            }
        } else {
            do {
                enabled = try legacyItem.isEnabled()
                status = enabled ? "登录后自动运行（macOS 12）" : "开启后，登录 Mac 时只启动 ChatGPT Proxy。"
            } catch {
                enabled = false
                status = error.localizedDescription
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        do {
            if #available(macOS 13.0, *) {
                if enabled {
                    if SMAppService.mainApp.status == .requiresApproval {
                        refresh()
                        openSystemSettings()
                        return
                    }
                    if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
                } else if SMAppService.mainApp.status != .notRegistered {
                    try SMAppService.mainApp.unregister()
                }
            } else {
                try legacyItem.setEnabled(enabled)
            }
            refresh()
        } catch {
            refresh()
            status = "更新登录启动失败：\(error.localizedDescription)"
        }
    }

    func openSystemSettings() {
        if #available(macOS 13.0, *) {
            SMAppService.openSystemSettingsLoginItems()
        } else {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preferences.users")!)
        }
    }
}
