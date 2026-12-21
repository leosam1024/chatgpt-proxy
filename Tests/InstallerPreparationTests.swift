import Foundation

func runInstallerPreparationTests(officialDiskImageURL: URL? = nil) async -> [String] {
    let intel = Int(NSBundleExecutableArchitectureX86_64)
    let arm64 = Int(NSBundleExecutableArchitectureARM64)
    let intel13 = ApplicationHost(supportsARM64: false, operatingSystemVersion: OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0))
    let apple13 = ApplicationHost(supportsARM64: true, operatingSystemVersion: OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0))
    let intel12 = ApplicationHost(supportsARM64: false, operatingSystemVersion: OperatingSystemVersion(majorVersion: 12, minorVersion: 7, patchVersion: 0))
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) { if !condition { failures.append(name) } }
    check(installerCompatibilityIssue(architectures: [intel, arm64], minimumSystemVersion: "13.0", host: intel13) == nil, "Universal installer supports Intel macOS 13")
    check(installerCompatibilityIssue(architectures: [intel, arm64], minimumSystemVersion: "13.0", host: apple13) == nil, "Universal installer supports Apple Silicon macOS 13")
    check(installerCompatibilityIssue(architectures: [intel, arm64], minimumSystemVersion: "13.0", host: intel12)?.contains("macOS 13.0") == true, "Installer minimum OS blocks macOS 12")
    check(installerCompatibilityIssue(architectures: [arm64], minimumSystemVersion: "13.0", host: intel13)?.contains("Intel") == true, "ARM-only installer blocks Intel")
    check(installerCompatibilityIssue(architectures: [], minimumSystemVersion: "13.0", host: apple13) != nil, "Unknown executable architecture is rejected")
    check(installerCompatibilityIssue(architectures: [intel], minimumSystemVersion: "13.0.1", host: intel13) != nil, "Installer checks minimum patch version")
    check(installerCompatibilityIssue(architectures: [intel], minimumSystemVersion: "13.x", host: intel13) != nil, "Invalid minimum OS is rejected")

    let fileManager = FileManager.default
    let temporaryURL = fileManager.temporaryDirectory.appendingPathComponent("ChatGPTInstallerTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? fileManager.removeItem(at: temporaryURL) }
    do {
        try fileManager.createDirectory(at: temporaryURL, withIntermediateDirectories: true)
        let executable = temporaryURL.appendingPathComponent("minimum-fixture")
        try compatibilityMachOFixture(architecture: intel, minimum: 14 << 16).write(to: executable)
        let binaryMinimum = try effectiveMinimumSystemVersion(executableURL: executable, architecture: intel, plistMinimum: "12.0")
        check(installerCompatibilityIssue(architectures: [intel], minimumSystemVersion: binaryMinimum, host: intel13)?.contains("14.0") == true, "Installer enforces executable minimum when plist understates it")
        let missingPlistMinimum = try effectiveMinimumSystemVersion(executableURL: executable, architecture: intel, plistMinimum: nil)
        check(installerCompatibilityIssue(architectures: [intel], minimumSystemVersion: missingPlistMinimum, host: intel13) != nil, "Installer enforces executable minimum with missing plist key")
        let strictPlistMinimum = try effectiveMinimumSystemVersion(executableURL: executable, architecture: intel, plistMinimum: "15.0")
        check(strictPlistMinimum == "15.0", "Installer preserves stricter plist minimum")
        do { _ = try effectiveMinimumSystemVersion(executableURL: executable, architecture: intel, plistMinimum: "invalid"); failures.append("Malformed installer plist minimum must fail closed") }
        catch { }

        let forgedApp = temporaryURL.appendingPathComponent("Install ChatGPT.app", isDirectory: true)
        let binaries = forgedApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fileManager.createDirectory(at: binaries, withIntermediateDirectories: true)
        try fileManager.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: binaries.appendingPathComponent("Installer"))
        let info: [String: Any] = ["CFBundleIdentifier": officialChatGPTInstallerBundleIdentifier, "CFBundleExecutable": "Installer", "CFBundlePackageType": "APPL", "LSMinimumSystemVersion": "13.0"]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: forgedApp.appendingPathComponent("Contents/Info.plist"))
        do {
            try verifyOfficialChatGPTInstaller(at: forgedApp, host: .current)
            failures.append("A forged bundle identifier must not substitute for OpenAI signature")
        } catch { }

        let corruptImage = temporaryURL.appendingPathComponent("invalid.dmg")
        try Data("not a disk image".utf8).write(to: corruptImage)
        do {
            _ = try await prepareChatGPTInstaller(diskImageURL: corruptImage)
            failures.append("A corrupt disk image must fail before mount/copy")
        } catch { }
        let children = try fileManager.contentsOfDirectory(atPath: temporaryURL.path)
        check(!children.contains(where: { $0.hasPrefix(".installer-") }), "Failed image preparation cleans only its own staging")
    } catch { failures.append("Fixture setup: \(error.localizedDescription)") }

    let startedAt = ProcessInfo.processInfo.systemUptime
    do {
        _ = try await runInstallerCommand(executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 0.1)
        failures.append("Installer tool timeout must stop the process")
    } catch InstallerPreparationError.timeout { }
    catch { failures.append("Unexpected timeout error: \(error.localizedDescription)") }
    check(ProcessInfo.processInfo.systemUptime - startedAt < 3, "Timeout completes promptly")

    let task = Task { try await runInstallerCommand(executableURL: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], timeout: 10) }
    try? await Task.sleep(nanoseconds: 100_000_000)
    task.cancel()
    do { _ = try await task.value; failures.append("User cancellation must stop the process") }
    catch is CancellationError { }
    catch { failures.append("Unexpected cancellation error: \(error.localizedDescription)") }

    let inheritedPipeStart = ProcessInfo.processInfo.systemUptime
    do {
        // The shell exits immediately; its descendant keeps both output pipes open.
        _ = try await runInstallerCommand(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "/bin/sleep 3 & exit 0"], timeout: 0.2)
        failures.append("A descendant holding a pipe must respect the full-operation timeout")
    } catch InstallerPreparationError.timeout { }
    catch { failures.append("Unexpected inherited-pipe error: \(error.localizedDescription)") }
    check(ProcessInfo.processInfo.systemUptime - inheritedPipeStart < 1.5, "Inherited output pipes cannot block past the operation deadline")

    let drainGraceStart = ProcessInfo.processInfo.systemUptime
    do {
        _ = try await runInstallerCommand(executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "/bin/sleep 4 & exit 0"], timeout: 10)
        failures.append("Post-exit output drain must have its own bound")
    } catch InstallerPreparationError.timeout { }
    catch { failures.append("Unexpected output-drain grace error: \(error.localizedDescription)") }
    check(ProcessInfo.processInfo.systemUptime - drainGraceStart < 2.5, "Output drain ends within its grace period instead of waiting for inherited EOF")

    if let officialDiskImageURL {
        do {
            // Preparation is read-only for the DMG and never executes the installer.
            let preparedURL = try await prepareChatGPTInstaller(diskImageURL: officialDiskImageURL)
            defer { try? fileManager.removeItem(at: preparedURL.deletingLastPathComponent()) }
            try verifyOfficialChatGPTInstaller(at: preparedURL, host: intel13)
            try verifyOfficialChatGPTInstaller(at: preparedURL, host: apple13)
            let infoURL = preparedURL.appendingPathComponent("Contents/Info.plist")
            var changed = try Data(contentsOf: infoURL)
            changed.append(0x0A)
            try changed.write(to: infoURL)
            do {
                try verifyOfficialChatGPTInstaller(at: preparedURL)
                failures.append("Tampered signed installer must be rejected")
            } catch { }
        } catch { failures.append("Official image preparation: \(error.localizedDescription)") }
    }
    return failures
}

#if INSTALLER_PREPARATION_STANDALONE
@main
struct InstallerPreparationTestRunner {
    static func main() async {
        let imageURL = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
        let failures = await runInstallerPreparationTests(officialDiskImageURL: imageURL)
        if !failures.isEmpty { failures.forEach { print("FAIL: \($0)") }; exit(1) }
        print("Installer preparation tests passed; no installer was executed.")
    }
}
#endif
