import Foundation

final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension URLSession {
    // Check both the declared and actual size: a proxy can omit Content-Length or use compression.
    func metadata(for request: URLRequest, limit: Int = 256 * 1024, delegate: URLSessionTaskDelegate? = nil) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await bytes(for: request, delegate: delegate)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else { return (Data(), http) }
        guard http.expectedContentLength <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        var body = Data()
        for try await byte in bytes {
            guard body.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            body.append(byte)
        }
        return (body, http)
    }
}
