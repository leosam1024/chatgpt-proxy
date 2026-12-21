import Darwin
import Foundation

struct ApplicationHost: Sendable {
    let supportsARM64: Bool
    let operatingSystemVersion: OperatingSystemVersion

    static var current: ApplicationHost {
        #if arch(arm64)
        let supportsARM64 = true
        #else
        // An Intel slice can run under Rosetta on Apple Silicon.
        let supportsARM64 = systemFlag("hw.optional.arm64") || systemFlag("sysctl.proc_translated")
        #endif
        return ApplicationHost(supportsARM64: supportsARM64, operatingSystemVersion: ProcessInfo.processInfo.operatingSystemVersion)
    }

    private static func systemFlag(_ name: String) -> Bool {
        var value: Int32 = 0
        var length = MemoryLayout<Int32>.size
        return sysctlbyname(name, &value, &length, nil, 0) == 0 && value == 1
    }
}

struct ChatGPTInstallation: Sendable {
    let applicationURL: URL
    let executableURL: URL
    let bundleIdentifier: String
    let version: String?
    let architectureSummary: String
    let minimumSystemVersion: String?
    let incompatibilityReason: String?

    var canLaunch: Bool { incompatibilityReason == nil }
}

private let intelArchitecture = Int(NSBundleExecutableArchitectureX86_64)
private let appleSiliconArchitecture = Int(NSBundleExecutableArchitectureARM64)
private let chatGPTBundleIdentifiers: Set<String> = ["com.openai.chat", "com.openai.codex"]

// Read only the selected Mach-O slice and a bounded load-command region. Do not launch
// external tools during preflight: this also runs before terminating an existing client.
enum ExecutableCompatibilityError: LocalizedError {
    case invalid
    var errorDescription: String? { "无法确认可执行文件的 macOS 最低版本，请重新安装应用。" }
}

private func systemVersionComponents(_ value: String) -> [Int]? {
    let parts = value.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) && Int($0) != nil }) else { return nil }
    return parts.compactMap { Int($0) } + Array(repeating: 0, count: 3 - parts.count)
}

func effectiveMinimumSystemVersion(executableURL: URL, architecture: Int, plistMinimum: String?) throws -> String {
    let binaryMinimum = try machOMinimumSystemVersion(executableURL: executableURL, architecture: architecture)
    guard let plistMinimum else { return binaryMinimum }
    guard let plistParts = systemVersionComponents(plistMinimum), let binaryParts = systemVersionComponents(binaryMinimum) else { throw ExecutableCompatibilityError.invalid }
    return plistParts.lexicographicallyPrecedes(binaryParts) ? binaryMinimum : plistMinimum
}

func machOMinimumSystemVersion(executableURL: URL, architecture: Int) throws -> String {
    // A forged bundle can point at a FIFO: open nonblocking before checking its type.
    let descriptor = executableURL.withUnsafeFileSystemRepresentation { path in
        path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) } ?? -1
    }
    guard descriptor >= 0 else { throw ExecutableCompatibilityError.invalid }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var status = stat()
    guard fstat(handle.fileDescriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size >= 32 else { throw ExecutableCompatibilityError.invalid }
    let fileSize = UInt64(status.st_size)
    func read(_ offset: UInt64, _ count: Int) throws -> Data {
        guard count >= 0, offset <= fileSize, UInt64(count) <= fileSize - offset else { throw ExecutableCompatibilityError.invalid }
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: count), data.count == count else { throw ExecutableCompatibilityError.invalid }
        return data
    }
    func word(_ data: Data, _ offset: Int, little: Bool) -> UInt32 {
        let bytes = Array(data[offset..<(offset + 4)])
        return little ? bytes.reversed().reduce(0) { ($0 << 8) | UInt32($1) } : bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }
    func wide(_ data: Data, _ offset: Int, little: Bool) -> UInt64 {
        let first = UInt64(word(data, offset, little: little))
        let second = UInt64(word(data, offset + 4, little: little))
        return little ? first | (second << 32) : (first << 32) | second
    }
    let header = try read(0, 32)
    let magic = word(header, 0, little: false)
    var sliceOffset: UInt64 = 0
    var sliceSize = fileSize
    if [UInt32(0xcafebabe), 0xbebafeca, 0xcafebabf, 0xbfbafeca].contains(magic) {
        let little = magic == 0xbebafeca || magic == 0xbfbafeca
        let fat64 = magic == 0xcafebabf || magic == 0xbfbafeca
        let count = Int(word(header, 4, little: little))
        guard (1...128).contains(count) else { throw ExecutableCompatibilityError.invalid }
        let entrySize = fat64 ? 32 : 20
        let table = try read(8, count * entrySize)
        var matches = 0
        for index in 0..<count {
            let entry = index * entrySize
            guard word(table, entry, little: little) == UInt32(architecture) else { continue }
            matches += 1
            sliceOffset = fat64 ? wide(table, entry + 8, little: little) : UInt64(word(table, entry + 8, little: little))
            sliceSize = fat64 ? wide(table, entry + 16, little: little) : UInt64(word(table, entry + 12, little: little))
        }
        guard matches == 1, sliceOffset >= UInt64(8 + count * entrySize), sliceOffset <= fileSize, sliceSize >= 32, sliceSize <= fileSize - sliceOffset else { throw ExecutableCompatibilityError.invalid }
    }
    let sliceHeader = try read(sliceOffset, 32)
    let sliceMagic = word(sliceHeader, 0, little: false)
    guard sliceMagic == 0xcffaedfe || sliceMagic == 0xfeedfacf else { throw ExecutableCompatibilityError.invalid }
    let little = sliceMagic == 0xcffaedfe
    guard word(sliceHeader, 4, little: little) == UInt32(architecture), word(sliceHeader, 12, little: little) == 2 else { throw ExecutableCompatibilityError.invalid }
    let commandCount = Int(word(sliceHeader, 16, little: little))
    let commandBytes = Int(word(sliceHeader, 20, little: little))
    guard commandCount > 0, commandCount <= 65_536, commandBytes <= 16 * 1_024 * 1_024, UInt64(commandBytes) <= sliceSize - 32, commandCount <= commandBytes / 8 else { throw ExecutableCompatibilityError.invalid }
    let commands = try read(sliceOffset + 32, commandBytes)
    var cursor = 0
    var minimum: UInt32?
    for _ in 0..<commandCount {
        guard cursor <= commandBytes - 8 else { throw ExecutableCompatibilityError.invalid }
        let command = word(commands, cursor, little: little)
        let size = Int(word(commands, cursor + 4, little: little))
        guard size >= 8, size % 8 == 0, size <= commandBytes - cursor else { throw ExecutableCompatibilityError.invalid }
        if command == 0x32 {
            guard size >= 24, word(commands, cursor + 8, little: little) == 1, Int(word(commands, cursor + 20, little: little)) <= (size - 24) / 8 else { throw ExecutableCompatibilityError.invalid }
            minimum = max(minimum ?? 0, word(commands, cursor + 12, little: little))
        } else if command == 0x24 {
            guard size >= 16 else { throw ExecutableCompatibilityError.invalid }
            minimum = max(minimum ?? 0, word(commands, cursor + 8, little: little))
        }
        cursor += size
    }
    guard cursor == commandBytes, let minimum, minimum >> 16 > 0 else { throw ExecutableCompatibilityError.invalid }
    let major = minimum >> 16
    let minor = (minimum >> 8) & 0xff
    let patch = minimum & 0xff
    return patch == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(patch)"
}

func chatGPTCompatibilityIssue(architectures: [Int], minimumSystemVersion: String?, requiresNativeExecution: Bool = false, host: ApplicationHost) -> String? {
    let hasIntel = architectures.contains(intelArchitecture)
    let hasAppleSilicon = architectures.contains(appleSiliconArchitecture)
    if host.supportsARM64 {
        if !hasAppleSilicon && (!hasIntel || requiresNativeExecution) {
            return "已安装的 ChatGPT 不支持这台 Mac 的 Apple Silicon 芯片，请安装支持 Apple Silicon 的客户端。"
        }
    } else if !hasIntel {
        return hasAppleSilicon
            ? "此 ChatGPT 客户端仅支持 Apple Silicon（M 系列），无法在 Intel Mac 上运行。代理工具和 Codex .env 功能仍可使用。"
            : "已安装的 ChatGPT 不包含 Intel 64 位程序，无法在这台 Mac 上运行。"
    }

    if let minimumSystemVersion {
        let components = minimumSystemVersion.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(components.count), components.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }), components.allSatisfy({ Int($0) != nil }) else {
            return "无法识别已安装 ChatGPT 的最低系统版本，请重新安装客户端。"
        }
        let required = components.compactMap { Int($0) } + Array(repeating: 0, count: 3 - components.count)
        let current = [host.operatingSystemVersion.majorVersion, host.operatingSystemVersion.minorVersion, host.operatingSystemVersion.patchVersion]
        if current.lexicographicallyPrecedes(required) {
            return "已安装的 ChatGPT 需要 macOS \(minimumSystemVersion) 或更高版本；这台 Mac 当前为 macOS \(current.map(String.init).joined(separator: "."))。代理工具本身支持 macOS 12 及以上。"
        }
    }
    return nil
}

func discoverChatGPTInstallation(candidateURLs: [URL]? = nil, host: ApplicationHost = .current) -> ChatGPTInstallation? {
    let candidates = candidateURLs ?? [
        URL(fileURLWithPath: "/Applications/ChatGPT.app", isDirectory: true),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/ChatGPT.app", isDirectory: true)
    ]
    let installations = candidates.compactMap { candidate -> ChatGPTInstallation? in
        let applicationURL = candidate.standardizedFileURL.resolvingSymlinksInPath()
        // Bundle caches metadata; installers replace this directory while our UI remains open.
        guard let infoData = try? Data(contentsOf: applicationURL.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: infoData, options: [], format: nil) as? [String: Any],
              let identifier = info["CFBundleIdentifier"] as? String, chatGPTBundleIdentifiers.contains(identifier),
              let executableName = info["CFBundleExecutable"] as? String, !executableName.isEmpty,
              executableName != ".", executableName != "..", executableName == (executableName as NSString).lastPathComponent else { return nil }
        let executableURL = applicationURL.appendingPathComponent("Contents/MacOS", isDirectory: true).appendingPathComponent(executableName)
        guard executableURL.resolvingSymlinksInPath().path.hasPrefix(applicationURL.path + "/"),
              FileManager.default.isExecutableFile(atPath: executableURL.path) else { return nil }
        let architectures = (CFBundleCopyExecutableArchitecturesForURL(executableURL as CFURL) as? [NSNumber])?.map(\.intValue) ?? []
        let architectureNames = [architectures.contains(appleSiliconArchitecture) ? "Apple Silicon" : nil, architectures.contains(intelArchitecture) ? "Intel" : nil].compactMap { $0 }
        let preferredArchitecture = host.supportsARM64 && architectures.contains(appleSiliconArchitecture) ? "arm64" : "x86_64"
        let perArchitectureMinimum = info["LSMinimumSystemVersionByArchitecture"] as? [String: String]
        var minimumSystemVersion = perArchitectureMinimum?[preferredArchitecture] ?? info["LSMinimumSystemVersion"] as? String
        var binaryIssue: String?
        if architectures.contains(host.supportsARM64 && architectures.contains(appleSiliconArchitecture) ? appleSiliconArchitecture : intelArchitecture) {
            do { minimumSystemVersion = try effectiveMinimumSystemVersion(executableURL: executableURL, architecture: preferredArchitecture == "arm64" ? appleSiliconArchitecture : intelArchitecture, plistMinimum: minimumSystemVersion) }
            catch { binaryIssue = ExecutableCompatibilityError.invalid.localizedDescription }
        }
        let incompatibilityReason = binaryIssue ?? chatGPTCompatibilityIssue(
            architectures: architectures,
            minimumSystemVersion: minimumSystemVersion,
            requiresNativeExecution: info["LSRequiresNativeExecution"] as? Bool ?? false,
            host: host
        )
        return ChatGPTInstallation(
            applicationURL: applicationURL,
            executableURL: executableURL,
            bundleIdentifier: identifier,
            version: info["CFBundleShortVersionString"] as? String,
            architectureSummary: architectureNames.isEmpty ? "未知架构" : architectureNames.joined(separator: " / "),
            minimumSystemVersion: minimumSystemVersion,
            incompatibilityReason: incompatibilityReason
        )
    }
    return installations.first(where: \.canLaunch) ?? installations.first
}
