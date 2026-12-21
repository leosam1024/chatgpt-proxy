import AppKit
import SwiftUI

let officialChatGPTDownloadPage = URL(string: "https://chatgpt.com/zh-Hans-CN/download/")!

@MainActor
private final class InstallerController: ObservableObject {
    enum Phase { case idle, downloading, preparing, launching, handedOff, cancelled, failed }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var receivedBytes: Int64 = 0
    @Published private(set) var expectedBytes: Int64?
    @Published private(set) var message = ""
    @Published private(set) var diskImageURL: URL?
    private var operation: Task<Void, Never>?
    private var operationID = UUID()

    var isBusy: Bool { phase == .downloading || phase == .preparing || phase == .launching }
    var canCancel: Bool { phase == .downloading || phase == .preparing }

    func start(configuration: ProxyConfiguration?) {
        guard !isBusy else { return }
        let runningInstallers = NSRunningApplication.runningApplications(withBundleIdentifier: officialChatGPTInstallerBundleIdentifier)
        let identifier = UUID()
        operationID = identifier
        receivedBytes = 0
        expectedBytes = nil
        diskImageURL = nil
        phase = runningInstallers.isEmpty ? .downloading : .preparing
        message = runningInstallers.isEmpty ? "正在准备下载官方安装器…" : "正在核验运行中安装器的 OpenAI 签名…"
        operation = Task {
            var downloadedURL: URL?
            var launchSubmitted = false
            do {
                for installer in runningInstallers where !installer.isTerminated {
                    guard let applicationURL = installer.bundleURL else {
                        throw InstallerPreparationError.invalid("无法核验运行中同名安装器的身份，请先退出它再重试。")
                    }
                    try await Task.detached(priority: .userInitiated) {
                        try verifyOfficialChatGPTInstaller(at: applicationURL)
                    }.value
                    try Task.checkCancellation()
                    if !installer.isTerminated {
                        installer.activate(options: [.activateIgnoringOtherApps])
                        phase = .handedOff
                        message = "已核验 OpenAI 签名，官方安装器正在运行，请在其窗口中继续操作。安装完成后使用「启动 ChatGPT」或「应用并重启…」应用代理配置。"
                        operation = nil
                        return
                    }
                }
                try Task.checkCancellation()
                phase = .downloading
                message = configuration == nil ? "正在直连下载官方安装器…" : "正在通过当前 HTTP 代理下载官方安装器…"
                let url = try await downloadChatGPTInstaller(configuration: configuration) { [weak self] received, expected in
                    Task { @MainActor [weak self] in
                        guard let self, self.operationID == identifier, self.phase == .downloading else { return }
                        self.receivedBytes = received
                        self.expectedBytes = expected
                    }
                }
                downloadedURL = url
                try Task.checkCancellation()
                phase = .preparing
                message = "正在校验安装包、OpenAI 签名和系统兼容性…"
                let installerURL = try await prepareChatGPTInstaller(diskImageURL: url)
                try Task.checkCancellation()
                phase = .launching
                message = "正在启动官方安装器…"
                launchSubmitted = true
                try await openInstaller(at: installerURL, configuration: configuration)
                // The official installer owns the installation from here. Keep its files while it runs.
                diskImageURL = url
                phase = .handedOff
                message = "官方安装器已启动，请按其界面完成安装或更新。安装完成后回到本工具，使用「启动 ChatGPT」或「应用并重启…」应用代理配置。"
            } catch {
                // A failed LaunchServices callback does not prove the installer is not running.
                // Retain its files after submitting launch; never remove a potentially active app.
                if launchSubmitted { diskImageURL = downloadedURL }
                else if let downloadedURL { try? removeChatGPTInstallerDownload(at: downloadedURL) }
                let isCancellationError = error is CancellationError || ((error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled)
                if Task.isCancelled || isCancellationError {
                    phase = .cancelled
                    message = isCancellationError ? "已取消下载或校验，可以重新开始。" : "已取消。\(error.localizedDescription)"
                } else {
                    phase = .failed
                    message = error.localizedDescription + (launchSubmitted ? " 安装包已保留，可在 Finder 中查看；重试前请确认是否已有安装器窗口。" : "")
                }
            }
            operation = nil
        }
    }

    func cancel() {
        guard canCancel else { return }
        message = "正在取消并清理临时文件…"
        operation?.cancel()
    }

    private func openInstaller(at url: URL, configuration: ProxyConfiguration?) async throws {
        let options = NSWorkspace.OpenConfiguration()
        options.activates = true
        options.createsNewApplicationInstance = false
        options.allowsRunningApplicationSubstitution = false
        if let configuration {
            let proxy = "http://\(proxyEndpoint(for: configuration))"
            options.environment = ["HTTP_PROXY": proxy, "HTTPS_PROXY": proxy, "ALL_PROXY": proxy, "http_proxy": proxy, "https_proxy": proxy, "all_proxy": proxy, "NO_PROXY": "", "no_proxy": ""]
        } else {
            options.environment = ["HTTP_PROXY": "", "HTTPS_PROXY": "", "ALL_PROXY": "", "http_proxy": "", "https_proxy": "", "all_proxy": ""]
        }
        if let codexHome = try? codexHomeURL() { options.environment["CODEX_HOME"] = codexHome.path }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.openApplication(at: url, configuration: options) { application, error in
                if let error { continuation.resume(throwing: error) }
                else if let application, application.bundleIdentifier == officialChatGPTInstallerBundleIdentifier {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: NSError(domain: "ChatGPTProxy.Installer", code: 1, userInfo: [NSLocalizedDescriptionKey: "系统未返回官方安装器进程，请重试或从官网下载。" ]))
                }
            }
        }
    }
}

@MainActor
struct ChatGPTInstallerView: View {
    let proxyConfiguration: ProxyConfiguration?
    let onClose: () -> Void
    @State private var useProxy = false
    @StateObject private var controller = InstallerController()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("安装或更新 ChatGPT", systemImage: "arrow.down.circle")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("从 OpenAI 下载并验证官方安装器。更新时可能需要退出 ChatGPT，请先保存工作。")
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                Picker("下载安装器", selection: $useProxy) {
                    Text("直连").tag(false)
                    Text("当前 HTTP 代理").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(controller.isBusy)
                if !useProxy {
                    Text("默认直连。下载失败时可切换到当前代理。").foregroundStyle(Color.supportingText)
                } else if let proxyConfiguration {
                    Text("通过 \(proxyEndpoint(for: proxyConfiguration)) 下载安装器。")
                        .foregroundStyle(Color.supportingText).textSelection(.enabled)
                } else {
                    InlineWarning(message: "代理地址或端口无效，请选择直连或返回修改。")
                }
                Text("安装包保存在临时目录。后续由官方安装器按其网络设置下载完整应用。")
                    .foregroundStyle(Color.supportingText).fixedSize(horizontal: false, vertical: true)
            }.font(.callout)
            if controller.phase == .downloading {
                if let total = controller.expectedBytes, total > 0 {
                    ProgressView(value: min(Double(controller.receivedBytes) / Double(total), 1))
                    Text("\(ByteCountFormatter.string(fromByteCount: controller.receivedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))")
                        .font(.callout).monospacedDigit()
                } else {
                    HStack { ProgressView().controlSize(.small); Text("已下载 \(ByteCountFormatter.string(fromByteCount: controller.receivedBytes, countStyle: .file))").font(.callout) }
                }
            } else if controller.isBusy { ProgressView().controlSize(.small) }
            if !controller.message.isEmpty {
                if controller.phase == .failed {
                    InlineWarning(message: controller.message)
                } else {
                    Text(controller.message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            if let diskImageURL = controller.diskImageURL {
                Button("在 Finder 中显示安装包") { NSWorkspace.shared.activateFileViewerSelecting([diskImageURL]) }
            }
            Divider()
            HStack {
                Link("官网下载页", destination: officialChatGPTDownloadPage)
                Spacer()
                if controller.isBusy {
                    Button("取消") { controller.cancel() }.disabled(!controller.canCancel)
                } else {
                    Button("关闭", action: onClose).keyboardShortcut(.cancelAction)
                    if controller.phase != .handedOff {
                        Button("下载并运行安装器") { controller.start(configuration: useProxy ? proxyConfiguration : nil) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(useProxy && proxyConfiguration == nil)
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled(controller.isBusy)
        .onDisappear { controller.cancel() }
    }
}
