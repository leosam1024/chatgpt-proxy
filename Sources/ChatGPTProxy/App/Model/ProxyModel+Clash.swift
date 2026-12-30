import AppKit

extension ProxyModel {
    func readVergeConfiguration() {
        do {
            let configuration = try ClashVergeConfiguration()
            if configuration.needsSetup {
                pendingVergeConfiguration = configuration
                pendingAlert = .enableVergeController
            } else {
                applyVergeConfiguration(configuration)
            }
        } catch { vergeConfigurationStatus = error.localizedDescription }
    }

    func enableVergeController() {
        guard let configuration = pendingVergeConfiguration else { return }
        pendingVergeConfiguration = nil
        do {
            let updated = try configuration.enableLocalController {
                NSWorkspace.shared.runningApplications.contains {
                    $0.bundleIdentifier == "io.github.clash-verge-rev.clash-verge-rev"
                }
            }
            preferences.guardSettings = try updated.settings(enabled: preferences.guardSettings.enabled)
            vergeConfigurationStatus = settingsStorageError == nil
                ? "配置已备份并更新。请重新打开 Clash Verge，再点击“检查 TUN”；控制接口未开放到局域网。"
                : "Clash Verge 配置已更新，但本软件配置保存失败。请先处理磁盘配置错误，再重新读取 Clash Verge 配置。"
        } catch { vergeConfigurationStatus = error.localizedDescription }
    }

    private func applyVergeConfiguration(_ configuration: ClashVergeConfiguration) {
        do {
            preferences.guardSettings = try configuration.settings(enabled: preferences.guardSettings.enabled)
            guard settingsStorageError == nil else {
                vergeConfigurationStatus = "已读取，但 ChatGPT Proxy 配置保存失败，请先处理磁盘配置错误。"
                return
            }
            vergeConfigurationStatus = "已读取控制接口与 Secret，未修改 Clash Verge；正在验证连接。"
            isCheckingGuardController = true
            Task {
                await LaunchGuard.shared.checkController()
                vergeConfigurationStatus = "已回填控制接口，Secret 仅保存在本机配置中。"
                isCheckingGuardController = false
            }
        } catch { vergeConfigurationStatus = error.localizedDescription }
    }
}
