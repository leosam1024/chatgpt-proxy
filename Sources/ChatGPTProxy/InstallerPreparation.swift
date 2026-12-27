import Darwin
import Foundation
import Security

let officialChatGPTInstallerBundleIdentifier = "com.openai.codex.installer"
private let officialInstallerName = "Install ChatGPT.app"
private let officialInstallerRequirement = "identifier \"com.openai.codex.installer\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"2DC432GLL2\""

enum InstallerPreparationError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        }
    }
}

func installerCompatibilityIssue(architectures: [Int], minimumSystemVersion: String?, requiresNativeExecution: Bool = false, host: ApplicationHost) -> String? {
    guard host.selectedArchitecture(in: architectures, requiresNativeExecution: requiresNativeExecution) != nil else {
        return host.supportsARM64 ? "官方安装器不包含这台 Mac 可运行的 64 位程序。" : "此官方安装器不支持 Intel Mac；代理工具和 Codex .env 功能仍可使用。"
    }
    guard let minimumSystemVersion else { return nil }
    guard let minimum = systemVersionComponents(minimumSystemVersion) else {
        return "官方安装器的最低系统版本信息无效。"
    }
    let current = host.versionComponents
    return current.lexicographicallyPrecedes(minimum) ? "官方安装器需要 macOS \(minimumSystemVersion) 或更高版本；当前为 macOS \(current.map(String.init).joined(separator: "."))。" : nil
}

func verifyOfficialChatGPTInstaller(at applicationURL: URL, host: ApplicationHost = .current) throws {
    let fileManager = FileManager.default
    let values = try applicationURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink != true,
          let bundle = Bundle(url: applicationURL), bundle.bundleIdentifier == officialChatGPTInstallerBundleIdentifier,
          let executableURL = bundle.executableURL,
          executableURL.resolvingSymlinksInPath().path.hasPrefix(applicationURL.resolvingSymlinksInPath().path + "/"),
          try executableURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
          fileManager.isExecutableFile(atPath: executableURL.path) else {
        throw InstallerPreparationError.invalid("镜像内没有可执行的官方 ChatGPT 安装器，或安装器权限/标识异常。")
    }
    var code: SecStaticCode?
    var requirement: SecRequirement?
    guard SecStaticCodeCreateWithPath(applicationURL as CFURL, SecCSFlags(), &code) == errSecSuccess, let code,
          SecRequirementCreateWithString(officialInstallerRequirement as CFString, SecCSFlags(), &requirement) == errSecSuccess,
          let requirement else {
        throw InstallerPreparationError.invalid("无法读取官方安装器签名。请重新下载。")
    }
    var signatureError: Unmanaged<CFError>?
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
    let signatureStatus = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &signatureError)
    if let signatureError { _ = signatureError.takeRetainedValue() }
    guard signatureStatus == errSecSuccess else {
        throw InstallerPreparationError.invalid("安装器签名校验失败，无法确认文件完整且由 OpenAI 发布（\(signatureStatus)）。请重新下载。")
    }
    let architectures = bundle.executableArchitectures?.map(\.intValue) ?? []
    let requiresNative = bundle.object(forInfoDictionaryKey: "LSRequiresNativeExecution") as? Bool ?? false
    let selected = host.selectedArchitecture(in: architectures, requiresNativeExecution: requiresNative)
    let perArchitecture = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersionByArchitecture") as? [String: String]
    var minimum: String?
    if let selected {
        let plistMinimum = perArchitecture?[selected.name] ?? bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String
        do { minimum = try effectiveMinimumSystemVersion(executableURL: executableURL, architecture: selected.cpu, plistMinimum: plistMinimum) }
        catch { throw InstallerPreparationError.invalid("无法确认官方安装器的可执行文件最低系统要求，请重新下载。") }
    }
    if let issue = installerCompatibilityIssue(architectures: architectures, minimumSystemVersion: minimum, requiresNativeExecution: requiresNative, host: host) {
        throw InstallerPreparationError.invalid(issue)
    }
}

private func installerImageIsMounted(at mountURL: URL) -> Bool {
    var mounted = stat()
    var parent = stat()
    return stat(mountURL.path, &mounted) == 0 && stat(mountURL.deletingLastPathComponent().path, &parent) == 0 && mounted.st_dev != parent.st_dev
}

private func detachInstallerImage(at mountURL: URL) async throws {
    // Cleanup must run even if the user cancelled the parent preparation task.
    try await Task.detached {
        guard installerImageIsMounted(at: mountURL) else { return }
        do {
            _ = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: ["detach", mountURL.path], timeout: 30)
        } catch {
            if installerImageIsMounted(at: mountURL) { throw error }
        }
    }.value
}

func prepareChatGPTInstaller(diskImageURL: URL, host: ApplicationHost = .current) async throws -> URL {
    let fileManager = FileManager.default
    let imageURL = diskImageURL.standardizedFileURL.resolvingSymlinksInPath()
    guard imageURL.isFileURL, (try? imageURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true, fileManager.isReadableFile(atPath: imageURL.path) else {
        throw InstallerPreparationError.invalid("无法读取已下载的 ChatGPT 安装镜像，请重新下载。")
    }
    let stagingURL = imageURL.deletingLastPathComponent().appendingPathComponent(".installer-\(UUID().uuidString)", isDirectory: true)
    let mountRoot = fileManager.temporaryDirectory.appendingPathComponent("ChatGPTProxyMount-\(UUID().uuidString)", isDirectory: true)
    let mountURL = mountRoot.appendingPathComponent("volume", isDirectory: true)
    let preparedURL = stagingURL.appendingPathComponent(officialInstallerName, isDirectory: true)
    var attachAttempted = false
    var detached = false
    do {
        try Task.checkCancellation()
        try fileManager.createDirectory(at: stagingURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try fileManager.createDirectory(at: mountURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: ["verify", imageURL.path])
        try Task.checkCancellation()
        attachAttempted = true
        _ = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: ["attach", "-readonly", "-nobrowse", "-noautoopen", "-plist", "-mountpoint", mountURL.path, imageURL.path])
        try Task.checkCancellation()
        let applications = try fileManager.contentsOfDirectory(at: mountURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]).filter { $0.pathExtension.lowercased() == "app" }
        guard applications.count == 1, let sourceURL = applications.first, sourceURL.lastPathComponent == officialInstallerName else {
            throw InstallerPreparationError.invalid("官方安装镜像的内容与预期不符，未找到唯一的 Install ChatGPT.app。")
        }
        try verifyOfficialChatGPTInstaller(at: sourceURL, host: host)
        try Task.checkCancellation()
        _ = try await runCheckedCommand(executableURL: URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["--rsrc", "--extattr", sourceURL.path, preparedURL.path])
        try verifyOfficialChatGPTInstaller(at: preparedURL, host: host)
        try await detachInstallerImage(at: mountURL)
        detached = true
        try Task.checkCancellation()
        try? fileManager.removeItem(at: mountRoot)
        return preparedURL
    } catch {
        let preparationError = error
        var detachError: Error?
        if attachAttempted && !detached {
            do { try await detachInstallerImage(at: mountURL); detached = true } catch { detachError = error }
        }
        if !attachAttempted || detached { try? fileManager.removeItem(at: mountRoot) }
        try? fileManager.removeItem(at: stagingURL)
        if let detachError {
            throw InstallerPreparationError.invalid("\(preparationError.localizedDescription) 安装镜像暂时无法卸载，位置：\(mountURL.path)。\(detachError.localizedDescription)")
        }
        throw preparationError
    }
}
