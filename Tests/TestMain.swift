import Foundation

@main
struct TestMain {
    @MainActor static func main() async throws {
        LidTimer.runIfRequested()
        let failures = runCompatibilityTests()
        guard failures.isEmpty else {
            throw NSError(domain: "CompatibilityTests", code: 1, userInfo: [NSLocalizedDescriptionKey: failures.joined(separator: "\n")])
        }
        print("Compatibility tests passed")
        try runClashVergeConfigurationTests()
        try await runLaunchGuardTests()
        try await runCommandTests()
        try await runCodexCLIUpdaterTests()
        try runTaskActivityTests()
        try runCodexMetricsTests()
        try runCodexUploadTests()
        try await runCodexHistoryTests()
        try await runCodexPriceTests()
        try runTaskWakeTests()
        try await runGlobalWakeTests()
        try runLoginStartupTests()
        try runConfigurationTransferTests()
        try await runBackgroundFeaturesTests()
        try await runModelTests()
        try runConfigurationTests()
        try runProxySettingsFileTests()
        try runConnectivityCacheTests()
        try runProxyBypassTests()
        try await runProbeTests()
        try await runInstallerDownloadTests()
        let installerFailures = await runInstallerPreparationTests()
        guard installerFailures.isEmpty else {
            throw NSError(domain: "InstallerTests", code: 1, userInfo: [NSLocalizedDescriptionKey: installerFailures.joined(separator: "\n")])
        }
        print("Installer preparation tests passed; no installer was executed")
        print("All tests passed")
    }
}
