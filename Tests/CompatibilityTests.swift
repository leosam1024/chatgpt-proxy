import Darwin
import Foundation

// Controlled Mach-O headers avoid depending on the test machine's /bin/echo OS target.
// These fixtures are inspected only; they are never executed.
func compatibilityMachOFixture(architecture: Int, minimum: UInt32, legacy: Bool = false, littleEndian: Bool = true, platform: UInt32 = 1) -> Data {
    var result = Data()
    func append(_ value: UInt32) {
        let shifts = littleEndian ? [0, 8, 16, 24] : [24, 16, 8, 0]
        for shift in shifts { result.append(UInt8(truncatingIfNeeded: value >> shift)) }
    }
    for value: UInt32 in [0xfeedfacf, UInt32(architecture), architecture == Int(NSBundleExecutableArchitectureX86_64) ? 3 : 0, 2, 1, legacy ? 16 : 24, 0, 0] { append(value) }
    if legacy {
        for value: UInt32 in [0x24, 16, minimum, minimum] { append(value) }
    } else {
        for value: UInt32 in [0x32, 24, platform, minimum, minimum, 0] { append(value) }
    }
    return result
}

func compatibilityUniversalFixture(_ slices: [(Int, Data)], fat64: Bool = false, littleEndian: Bool = false) -> Data {
    var result = Data()
    func append(_ value: UInt32) {
        for shift in littleEndian ? [0, 8, 16, 24] : [24, 16, 8, 0] { result.append(UInt8(truncatingIfNeeded: value >> shift)) }
    }
    func appendWide(_ value: UInt64) {
        if littleEndian { append(UInt32(truncatingIfNeeded: value)); append(UInt32(value >> 32)) }
        else { append(UInt32(value >> 32)); append(UInt32(truncatingIfNeeded: value)) }
    }
    append(fat64 ? 0xcafebabf : 0xcafebabe)
    append(UInt32(slices.count))
    var offset = 8 + slices.count * (fat64 ? 32 : 20)
    for (architecture, slice) in slices {
        append(UInt32(architecture)); append(architecture == Int(NSBundleExecutableArchitectureX86_64) ? 3 : 0)
        if fat64 { appendWide(UInt64(offset)); appendWide(UInt64(slice.count)); append(0); append(0) }
        else { append(UInt32(offset)); append(UInt32(slice.count)); append(0) }
        offset += slice.count
    }
    for (_, slice) in slices { result.append(slice) }
    return result
}

func runCompatibilityTests() -> [String] {
    let intel = Int(NSBundleExecutableArchitectureX86_64)
    let arm64 = Int(NSBundleExecutableArchitectureARM64)
    let intelHost = ApplicationHost(supportsARM64: false, operatingSystemVersion: OperatingSystemVersion(majorVersion: 12, minorVersion: 7, patchVersion: 6))
    let appleHost = ApplicationHost(supportsARM64: true, operatingSystemVersion: OperatingSystemVersion(majorVersion: 14, minorVersion: 1, patchVersion: 0))
    var failures: [String] = []
    func check(_ condition: Bool, _ name: String) {
        if !condition { failures.append(name) }
    }

    check(chatGPTCompatibilityIssue(architectures: [intel, arm64], minimumSystemVersion: "12.0", host: intelHost) == nil, "Universal app runs on Intel macOS 12")
    check(chatGPTCompatibilityIssue(architectures: [intel, arm64], minimumSystemVersion: "12.0", host: appleHost) == nil, "Universal app runs on Apple Silicon")
    check(chatGPTCompatibilityIssue(architectures: [arm64], minimumSystemVersion: "12.0", host: intelHost)?.contains("Intel") == true, "ARM-only client explains Intel incompatibility")
    check(chatGPTCompatibilityIssue(architectures: [arm64], minimumSystemVersion: "12.0", host: appleHost) == nil, "Rosetta host detection permits native ARM client")
    check(chatGPTCompatibilityIssue(architectures: [intel], minimumSystemVersion: "12.0", host: appleHost) == nil, "Intel client may use Rosetta on Apple Silicon")
    check(chatGPTCompatibilityIssue(architectures: [intel], minimumSystemVersion: "12.0", requiresNativeExecution: true, host: appleHost) != nil, "Native-only Intel client cannot use Rosetta")
    check(chatGPTCompatibilityIssue(architectures: [], minimumSystemVersion: "12.0", host: appleHost) != nil, "Unknown executable architecture fails closed")
    check(chatGPTCompatibilityIssue(architectures: [intel], minimumSystemVersion: "13.0", host: intelHost)?.contains("macOS 13.0") == true, "Client minimum OS is checked independently of launcher")
    check(chatGPTCompatibilityIssue(architectures: [intel], minimumSystemVersion: "12.10", host: intelHost) != nil, "Version numbers compare numerically")
    check(chatGPTCompatibilityIssue(architectures: [arm64], minimumSystemVersion: "14.1", host: appleHost) == nil, "Exact minimum OS version is accepted")
    check(chatGPTCompatibilityIssue(architectures: [arm64], minimumSystemVersion: "14.1.1", host: appleHost) != nil, "Minimum OS patch version is enforced")
    check(chatGPTCompatibilityIssue(architectures: [intel], minimumSystemVersion: "invalid", host: intelHost) != nil, "Malformed minimum OS fails closed")
    check(chatGPTCompatibilityIssue(architectures: [intel], minimumSystemVersion: nil, host: intelHost) == nil, "Missing optional minimum OS is supported")
    check(discoverChatGPTInstallation(candidateURLs: [], host: intelHost) == nil, "Missing installation returns nil")

    let fileManager = FileManager.default
    let fixtureRoot = fileManager.temporaryDirectory.appendingPathComponent("ChatGPTCompatibilityTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? fileManager.removeItem(at: fixtureRoot) }
    do {
        let applicationURL = fixtureRoot.appendingPathComponent("ChatGPT.app", isDirectory: true)
        let binariesURL = applicationURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fileManager.createDirectory(at: binariesURL, withIntermediateDirectories: true)
        let executableURL = binariesURL.appendingPathComponent("ChatGPT")
        let universal = compatibilityUniversalFixture([(intel, compatibilityMachOFixture(architecture: intel, minimum: 12 << 16)), (arm64, compatibilityMachOFixture(architecture: arm64, minimum: 12 << 16))])
        try universal.write(to: executableURL)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executableURL.path)
        let infoURL = applicationURL.appendingPathComponent("Contents/Info.plist")
        var info: [String: Any] = ["CFBundleIdentifier": "com.openai.chat", "CFBundleExecutable": "ChatGPT", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.0", "LSMinimumSystemVersion": "12.0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL)
        let host = ApplicationHost(supportsARM64: ApplicationHost.current.supportsARM64, operatingSystemVersion: OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0))
        let before = discoverChatGPTInstallation(candidateURLs: [applicationURL], host: host)
        check(before?.version == "1.0" && before?.minimumSystemVersion == "12.0" && before?.canLaunch == true, "Fresh installation metadata is readable")

        let sibling = fixtureRoot.appendingPathComponent("unrelated-executable")
        try fileManager.moveItem(at: executableURL, to: sibling)
        try fileManager.createSymbolicLink(at: executableURL, withDestinationURL: sibling)
        check(discoverChatGPTInstallation(candidateURLs: [applicationURL], host: host) == nil, "A linked executable outside the app cannot pass restart preflight")
        try fileManager.removeItem(at: executableURL)
        try fileManager.createDirectory(at: executableURL, withIntermediateDirectories: false)
        check(discoverChatGPTInstallation(candidateURLs: [applicationURL], host: host) == nil, "A searchable directory is not an executable client")
        try fileManager.removeItem(at: executableURL)
        try fileManager.moveItem(at: sibling, to: executableURL)

        info["CFBundleShortVersionString"] = "2.0"
        info["LSMinimumSystemVersion"] = "14.0"
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL)
        let after = discoverChatGPTInstallation(candidateURLs: [applicationURL], host: host)
        check(after?.version == "2.0" && after?.minimumSystemVersion == "14.0" && after?.canLaunch == false, "Updating the same app path refreshes version and OS compatibility immediately")

        info["LSMinimumSystemVersion"] = "12.0"
        let mixedMinimum = compatibilityUniversalFixture([(intel, compatibilityMachOFixture(architecture: intel, minimum: 12 << 16, legacy: true)), (arm64, compatibilityMachOFixture(architecture: arm64, minimum: (14 << 16) | (1 << 8) | 2))])
        try mixedMinimum.write(to: executableURL)
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL)
        let nativeIntel = discoverChatGPTInstallation(candidateURLs: [applicationURL], host: intelHost)
        let nativeARM = discoverChatGPTInstallation(candidateURLs: [applicationURL], host: appleHost)
        check(nativeIntel?.canLaunch == true && nativeIntel?.minimumSystemVersion == "12.0", "Universal binary checks Intel slice independently")
        check(nativeARM?.canLaunch == false && nativeARM?.minimumSystemVersion == "14.1.2", "Binary minimum overrides understated plist for native ARM slice")
        info.removeValue(forKey: "LSMinimumSystemVersion")
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL)
        check(discoverChatGPTInstallation(candidateURLs: [applicationURL], host: appleHost)?.canLaunch == false, "Missing plist minimum still enforces binary minimum")
        info["LSMinimumSystemVersionByArchitecture"] = ["arm64": "15.0", "x86_64": "12.0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL)
        check(discoverChatGPTInstallation(candidateURLs: [applicationURL], host: appleHost)?.minimumSystemVersion == "15.0", "Stricter architecture-specific plist minimum is preserved")
        try compatibilityMachOFixture(architecture: intel, minimum: 12 << 16).write(to: executableURL)
        check(discoverChatGPTInstallation(candidateURLs: [applicationURL], host: appleHost)?.canLaunch == true, "ARM host checks Intel slice when Rosetta is permitted")

        for fat64 in [false, true] {
            for littleEndian in [false, true] {
                let fixture = compatibilityUniversalFixture([(intel, compatibilityMachOFixture(architecture: intel, minimum: 12 << 16, littleEndian: littleEndian)), (arm64, compatibilityMachOFixture(architecture: arm64, minimum: 14 << 16))], fat64: fat64, littleEndian: littleEndian)
                try fixture.write(to: executableURL)
                let parsedMinimum = try machOMinimumSystemVersion(executableURL: executableURL, architecture: intel)
                check(parsedMinimum == "12.0", "Fat 32/64 and swapped-endian headers parse selected slice")
            }
        }
        let fifoURL = fixtureRoot.appendingPathComponent("executable-fifo")
        if mkfifo(fifoURL.path, 0o600) == 0 {
            do { _ = try machOMinimumSystemVersion(executableURL: fifoURL, architecture: intel); failures.append("FIFO executable must be rejected without waiting for a writer") }
            catch { }
        } else { failures.append("Unable to create FIFO compatibility fixture") }
        let malformedFixtures = [
            Data("not a Mach-O".utf8),
            Data(compatibilityMachOFixture(architecture: intel, minimum: 12 << 16).dropLast()),
            compatibilityMachOFixture(architecture: arm64, minimum: 12 << 16),
            compatibilityMachOFixture(architecture: intel, minimum: 12 << 16, platform: 2),
            compatibilityMachOFixture(architecture: intel, minimum: 0)
        ]
        for fixture in malformedFixtures {
            try fixture.write(to: executableURL)
            do { _ = try machOMinimumSystemVersion(executableURL: executableURL, architecture: intel); failures.append("Invalid or incompatible Mach-O must fail closed") }
            catch { }
        }
        try universal.write(to: executableURL)
        var invalidCommand = compatibilityMachOFixture(architecture: intel, minimum: 12 << 16)
        invalidCommand[36] = 0 // zero-sized load command
        try invalidCommand.write(to: executableURL)
        do { _ = try machOMinimumSystemVersion(executableURL: executableURL, architecture: intel); failures.append("Zero-sized load command must fail closed") }
        catch { }
        check(discoverChatGPTInstallation(candidateURLs: [applicationURL], host: intelHost)?.canLaunch == false, "Malformed executable cannot pass application preflight")
        info["CFBundleIdentifier"] = "com.example.not-chatgpt"
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: infoURL)
        check(discoverChatGPTInstallation(candidateURLs: [applicationURL], host: host) == nil, "Updating the same app path refreshes its identity immediately")
    } catch { failures.append("Fresh metadata regression fixture: \(error.localizedDescription)") }
    return failures
}

#if COMPATIBILITY_STANDALONE
@main
struct CompatibilityTestRunner {
    static func main() {
        let failures = runCompatibilityTests()
        if !failures.isEmpty {
            failures.forEach { print("FAIL: \($0)") }
            exit(1)
        }
        print("Compatibility tests passed")
    }
}
#endif
