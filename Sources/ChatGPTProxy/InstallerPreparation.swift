import Darwin
import Foundation
import Security

let officialChatGPTInstallerBundleIdentifier = "com.openai.codex.installer"
private let officialInstallerName = "Install ChatGPT.app"
private let officialInstallerRequirement = "identifier \"com.openai.codex.installer\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"2DC432GLL2\""

enum InstallerPreparationError: LocalizedError {
    case invalid(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        case .timeout(let tool): return "\(tool) 处理安装器超时，操作已停止。"
        }
    }
}

// Keep cancellation and timeout decisions synchronized with process creation and teardown.
private final class InstallerCommandController: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var timedOut = false
    private var timeoutWork: DispatchWorkItem?
    private var drainTimeoutWork: DispatchWorkItem?
    private var killWork: DispatchWorkItem?

    func start(_ child: Process, timeout: TimeInterval) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        try child.run()
        process = child
        let work = DispatchWorkItem { [weak self] in self?.stop(isTimeout: true) }
        timeoutWork = work
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: work)
    }

    func stop(isTimeout: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        if isTimeout { timedOut = true } else { cancelled = true }
        guard let child = process, child.isRunning else { return }
        child.terminate()
        let work = DispatchWorkItem { [weak self, weak child] in
            guard let self, let child else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            if self.process === child && child.isRunning { Darwin.kill(child.processIdentifier, SIGKILL) }
        }
        killWork = work
        DispatchQueue.global().asyncAfter(deadline: .now() + 1, execute: work)
    }

    func finish() -> (cancelled: Bool, timedOut: Bool) {
        lock.lock()
        defer { lock.unlock() }
        process = nil
        timeoutWork?.cancel()
        drainTimeoutWork?.cancel()
        killWork?.cancel()
        return (cancelled, timedOut)
    }

    var shouldStopReading: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled || timedOut
    }

    func beginOutputDrainGracePeriod() {
        lock.lock()
        defer { lock.unlock() }
        // A descendant may inherit stdout/stderr after the command itself exits.
        // Keep the original deadline active, and also bound this final drain.
        let work = DispatchWorkItem { [weak self] in self?.stop(isTimeout: true) }
        drainTimeoutWork = work
        DispatchQueue.global().asyncAfter(deadline: .now() + 1, execute: work)
    }
}

private final class InstallerCommandBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var contents = Data()
    private var readError: String?

    func drain(_ handle: FileHandle, controller: InstallerCommandController) {
        defer { try? handle.close() }
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            recordReadError()
            return
        }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while !controller.shouldStopReading {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count > 0 {
                lock.lock()
                // Keep a bounded diagnostic buffer while continuing to drain the pipe.
                contents.append(contentsOf: buffer.prefix(min(count, max(0, 1_048_576 - contents.count))))
                lock.unlock()
                continue
            }
            if count == 0 { return }
            if errno == EINTR { continue }
            guard errno == EAGAIN || errno == EWOULDBLOCK else { recordReadError(); return }
            var descriptorState = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let pollResult = Darwin.poll(&descriptorState, 1, 100)
            if pollResult < 0 && errno != EINTR { recordReadError(); return }
            if descriptorState.revents & Int16(POLLNVAL) != 0 { recordReadError(); return }
        }
    }

    private func recordReadError() {
        let code = errno
        lock.lock()
        readError = "无法读取安装工具输出（\(code)）。"
        lock.unlock()
    }

    var failure: String? {
        lock.lock()
        defer { lock.unlock() }
        return readError
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return contents
    }
}

func runInstallerCommand(executableURL: URL, arguments: [String], timeout: TimeInterval = 60) async throws -> Data {
    let controller = InstallerCommandController()
    return try await withTaskCancellationHandler(operation: {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let output = Pipe()
                let errors = Pipe()
                process.executableURL = executableURL
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = errors
                do {
                    try controller.start(process, timeout: timeout)
                    let readers = DispatchGroup()
                    let outputBuffer = InstallerCommandBuffer()
                    let errorBuffer = InstallerCommandBuffer()
                    readers.enter()
                    DispatchQueue.global().async { outputBuffer.drain(output.fileHandleForReading, controller: controller); readers.leave() }
                    readers.enter()
                    DispatchQueue.global().async { errorBuffer.drain(errors.fileHandleForReading, controller: controller); readers.leave() }
                    process.waitUntilExit()
                    controller.beginOutputDrainGracePeriod()
                    readers.wait()
                    let result = controller.finish()
                    if result.cancelled { throw CancellationError() }
                    if result.timedOut { throw InstallerPreparationError.timeout(executableURL.lastPathComponent) }
                    if let failure = outputBuffer.failure ?? errorBuffer.failure { throw InstallerPreparationError.invalid(failure) }
                    guard process.terminationReason == .exit && process.terminationStatus == 0 else {
                        let detail = String(data: errorBuffer.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        throw InstallerPreparationError.invalid("\(executableURL.lastPathComponent) 无法处理安装器（\(process.terminationStatus)）。\(String(detail.prefix(500)))")
                    }
                    continuation.resume(returning: outputBuffer.data)
                } catch {
                    _ = controller.finish()
                    continuation.resume(throwing: error)
                }
            }
        }
    }, onCancel: { controller.stop() })
}

func installerCompatibilityIssue(architectures: [Int], minimumSystemVersion: String?, requiresNativeExecution: Bool = false, host: ApplicationHost) -> String? {
    let intel = Int(NSBundleExecutableArchitectureX86_64)
    let arm64 = Int(NSBundleExecutableArchitectureARM64)
    if host.supportsARM64 {
        guard architectures.contains(arm64) || (architectures.contains(intel) && !requiresNativeExecution) else { return "官方安装器不包含这台 Mac 可运行的 64 位程序。" }
    } else if !architectures.contains(intel) {
        return "此官方安装器不支持 Intel Mac；代理工具和 Codex .env 功能仍可使用。"
    }
    guard let minimumSystemVersion else { return nil }
    let parts = minimumSystemVersion.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) && Int($0) != nil }) else {
        return "官方安装器的最低系统版本信息无效。"
    }
    let minimum = parts.compactMap { Int($0) } + Array(repeating: 0, count: 3 - parts.count)
    let current = [host.operatingSystemVersion.majorVersion, host.operatingSystemVersion.minorVersion, host.operatingSystemVersion.patchVersion]
    return current.lexicographicallyPrecedes(minimum) ? "官方安装器需要 macOS \(minimumSystemVersion) 或更高版本；当前为 macOS \(current.map(String.init).joined(separator: "."))。" : nil
}

func verifyOfficialChatGPTInstaller(at applicationURL: URL, host: ApplicationHost = .current) throws {
    let fileManager = FileManager.default
    let values = try applicationURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink != true,
          let bundle = Bundle(url: applicationURL), bundle.bundleIdentifier == officialChatGPTInstallerBundleIdentifier,
          let executableURL = bundle.executableURL,
          executableURL.resolvingSymlinksInPath().path.hasPrefix(applicationURL.resolvingSymlinksInPath().path + "/"),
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
    let selectedArchitecture = host.supportsARM64 && architectures.contains(Int(NSBundleExecutableArchitectureARM64)) ? "arm64" : "x86_64"
    let perArchitecture = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersionByArchitecture") as? [String: String]
    let plistMinimum = perArchitecture?[selectedArchitecture] ?? bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String
    // Preserve the architecture-specific explanation before parsing the selected slice.
    if let issue = installerCompatibilityIssue(architectures: architectures, minimumSystemVersion: nil, requiresNativeExecution: bundle.object(forInfoDictionaryKey: "LSRequiresNativeExecution") as? Bool ?? false, host: host) {
        throw InstallerPreparationError.invalid(issue)
    }
    let minimum: String
    do { minimum = try effectiveMinimumSystemVersion(executableURL: executableURL, architecture: selectedArchitecture == "arm64" ? Int(NSBundleExecutableArchitectureARM64) : Int(NSBundleExecutableArchitectureX86_64), plistMinimum: plistMinimum) }
    catch { throw InstallerPreparationError.invalid("无法确认官方安装器的可执行文件最低系统要求，请重新下载。") }
    if let issue = installerCompatibilityIssue(architectures: architectures, minimumSystemVersion: minimum, requiresNativeExecution: bundle.object(forInfoDictionaryKey: "LSRequiresNativeExecution") as? Bool ?? false, host: host) {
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
            _ = try await runInstallerCommand(executableURL: URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: ["detach", mountURL.path], timeout: 30)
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
        _ = try await runInstallerCommand(executableURL: URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: ["verify", imageURL.path])
        try Task.checkCancellation()
        attachAttempted = true
        _ = try await runInstallerCommand(executableURL: URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: ["attach", "-readonly", "-nobrowse", "-noautoopen", "-plist", "-mountpoint", mountURL.path, imageURL.path])
        try Task.checkCancellation()
        let applications = try fileManager.contentsOfDirectory(at: mountURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]).filter { $0.pathExtension.lowercased() == "app" }
        guard applications.count == 1, let sourceURL = applications.first, sourceURL.lastPathComponent == officialInstallerName else {
            throw InstallerPreparationError.invalid("官方安装镜像的内容与预期不符，未找到唯一的 Install ChatGPT.app。")
        }
        try verifyOfficialChatGPTInstaller(at: sourceURL, host: host)
        try Task.checkCancellation()
        _ = try await runInstallerCommand(executableURL: URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["--rsrc", "--extattr", sourceURL.path, preparedURL.path])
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
