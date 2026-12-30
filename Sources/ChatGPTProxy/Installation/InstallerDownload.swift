import CFNetwork
import Foundation

let officialChatGPTInstallerURL = URL(string: "https://persistent.oaistatic.com/codex-app-prod/ChatGPTInstaller.dmg")!

enum InstallerDownloadError: LocalizedError {
    case invalidProxy
    case invalidResponse
    case httpStatus(Int)
    case redirectRejected
    case authenticationRequired
    case emptyDownload
    case unrecognizedDownload

    var errorDescription: String? {
        switch self {
        case .invalidProxy: return "下载代理地址或端口无效。"
        case .invalidResponse: return "官方下载服务器未返回有效的 HTTP 响应。"
        case let .httpStatus(code): return "官方下载失败：HTTP \(code)。"
        case .redirectRejected: return "官方下载地址发生重定向，已停止下载。请使用界面中的官方下载页面。"
        case .authenticationRequired: return "下载连接要求身份验证，请检查代理设置。"
        case .emptyDownload: return "官方下载文件为空，请稍后重试。"
        case .unrecognizedDownload: return "该文件不是本次运行创建的安装包，未进行清理。"
        }
    }
}

private final class InstallerDownloadRegistry: @unchecked Sendable {
    static let shared = InstallerDownloadRegistry()
    private let lock = NSLock()
    private var completedDownloads = Set<URL>()

    func register(_ url: URL) {
        lock.lock()
        completedDownloads.insert(url.standardizedFileURL)
        lock.unlock()
    }

    func remove(_ url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        let normalized = url.standardizedFileURL
        let directory = normalized.deletingLastPathComponent()
        guard normalized.isFileURL, normalized.lastPathComponent == "ChatGPTInstaller.dmg", UUID(uuidString: directory.lastPathComponent) != nil,
              completedDownloads.contains(normalized) else { throw InstallerDownloadError.unrecognizedDownload }
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw InstallerDownloadError.unrecognizedDownload }
        try FileManager.default.removeItem(at: directory)
        completedDownloads.remove(normalized)
    }
}

func installerDownloadSessionConfiguration(proxy: ProxyConfiguration?, requestTimeout: TimeInterval = 60, resourceTimeout: TimeInterval = 1_800) -> URLSessionConfiguration {
    let session = URLSessionConfiguration.ephemeral
    session.urlCache = nil
    session.requestCachePolicy = .reloadIgnoringLocalCacheData
    session.httpCookieStorage = nil
    session.httpShouldSetCookies = false
    session.urlCredentialStorage = nil
    session.timeoutIntervalForRequest = requestTimeout
    session.timeoutIntervalForResource = resourceTimeout
    // An explicit dictionary also disables system PAC/SOCKS settings for direct downloads.
    var proxies: [AnyHashable: Any] = [
        kCFNetworkProxiesHTTPEnable as String: 0,
        kCFNetworkProxiesHTTPSEnable as String: 0,
        kCFNetworkProxiesSOCKSEnable as String: 0,
        kCFNetworkProxiesProxyAutoConfigEnable as String: 0,
        kCFNetworkProxiesProxyAutoDiscoveryEnable as String: 0,
        kCFNetworkProxiesExcludeSimpleHostnames as String: 0,
        kCFNetworkProxiesExceptionsList as String: [] as [String]
    ]
    if let proxy {
        proxies[kCFNetworkProxiesHTTPEnable as String] = 1
        proxies[kCFNetworkProxiesHTTPSEnable as String] = 1
        proxies[kCFNetworkProxiesHTTPProxy as String] = proxy.host
        proxies[kCFNetworkProxiesHTTPSProxy as String] = proxy.host
        proxies[kCFNetworkProxiesHTTPPort as String] = proxy.port
        proxies[kCFNetworkProxiesHTTPSPort as String] = proxy.port
    }
    session.connectionProxyDictionary = proxies
    return session
}

// A session retains its delegate until invalidation. All cross-thread state is guarded by lock;
// the serial delegate queue also keeps finishing the temporary file ahead of task completion.
final class ChatGPTInstallerDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let sourceURL: URL
    private let proxy: ProxyConfiguration?
    private let temporaryRootURL: URL
    private let requestTimeout: TimeInterval
    private let resourceTimeout: TimeInterval
    private let progress: @Sendable (Int64, Int64?) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var directoryURL: URL?
    private var completedURL: URL?
    private var downloadError: Error?
    private var cancelled = false
    private var completed = false

    // Custom URL/root are internal injection points for loopback-only tests. The UI uses the fixed public function below.
    init(sourceURL: URL = officialChatGPTInstallerURL, proxy: ProxyConfiguration?, temporaryRootURL: URL = FileManager.default.temporaryDirectory.appendingPathComponent("ChatGPTProxy-Installers", isDirectory: true), requestTimeout: TimeInterval = 60, resourceTimeout: TimeInterval = 1_800, progress: @escaping @Sendable (Int64, Int64?) -> Void) {
        self.sourceURL = sourceURL
        self.proxy = proxy
        self.temporaryRootURL = temporaryRootURL
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
        self.progress = progress
        super.init()
    }

    func download() async throws -> URL {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { begin($0) }
        }, onCancel: { cancel() })
    }

    private func begin(_ continuation: CheckedContinuation<URL, Error>) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        guard self.continuation == nil, !completed else {
            lock.unlock()
            continuation.resume(throwing: InstallerDownloadError.invalidResponse)
            return
        }
        self.continuation = continuation
        do {
            if let proxy, proxy.host.isEmpty || !(1...65535).contains(proxy.port) { throw InstallerDownloadError.invalidProxy }
            let directory = temporaryRootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            directoryURL = directory
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            queue.qualityOfService = .utility
            let configuration = installerDownloadSessionConfiguration(proxy: proxy, requestTimeout: requestTimeout, resourceTimeout: resourceTimeout)
            let newSession = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            var request = URLRequest(url: sourceURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = requestTimeout
            let task = newSession.downloadTask(with: request)
            session = newSession
            downloadTask = task
            lock.unlock()
            progress(0, nil)
            task.resume()
        } catch {
            completed = true
            self.continuation = nil
            let directory = directoryURL
            lock.unlock()
            if let directory { try? FileManager.default.removeItem(at: directory) }
            continuation.resume(throwing: error)
        }
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        let task = downloadTask
        lock.unlock()
        task?.cancel()
    }

    private func recordError(_ error: Error) {
        lock.lock()
        if downloadError == nil { downloadError = error }
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        recordError(InstallerDownloadError.redirectRejected)
        completionHandler(nil)
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
            completionHandler(.performDefaultHandling, nil)
        } else {
            recordError(InstallerDownloadError.authenticationRequired)
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.lock()
        let shouldReport = !cancelled && !completed
        lock.unlock()
        if shouldReport { progress(totalBytesWritten, totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, !completed else { return }
        do {
            guard let response = downloadTask.response as? HTTPURLResponse, let directoryURL else { throw InstallerDownloadError.invalidResponse }
            guard response.statusCode == 200 else { throw InstallerDownloadError.httpStatus(response.statusCode) }
            let attributes = try FileManager.default.attributesOfItem(atPath: location.path)
            guard let size = attributes[.size] as? NSNumber, size.int64Value > 0 else { throw InstallerDownloadError.emptyDownload }
            let destination = directoryURL.appendingPathComponent("ChatGPTInstaller.dmg", isDirectory: false)
            // moveItem refuses to replace another file. Each attempt also has its own UUID directory.
            try FileManager.default.moveItem(at: location, to: destination)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            completedURL = destination
        } catch { downloadError = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        let continuation = continuation
        let directory = directoryURL
        let resultURL = completedURL
        let failure: Error? = cancelled ? CancellationError() : (downloadError ?? error)
        self.continuation = nil
        self.session = nil
        downloadTask = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
        if let failure {
            if let directory { try? FileManager.default.removeItem(at: directory) }
            continuation?.resume(throwing: failure)
        } else if let resultURL {
            InstallerDownloadRegistry.shared.register(resultURL)
            continuation?.resume(returning: resultURL)
        } else {
            if let directory { try? FileManager.default.removeItem(at: directory) }
            continuation?.resume(throwing: InstallerDownloadError.invalidResponse)
        }
    }
}

func downloadChatGPTInstaller(configuration: ProxyConfiguration?, progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL {
    try await ChatGPTInstallerDownload(proxy: configuration, progress: progress).download()
}

func removeChatGPTInstallerDownload(at diskImageURL: URL) throws {
    try InstallerDownloadRegistry.shared.remove(diskImageURL)
}
