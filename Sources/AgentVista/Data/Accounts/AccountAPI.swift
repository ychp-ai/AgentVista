import Foundation

enum AccountAPI {
    static let maximumResponseBytes = 512 * 1_024
    static let timeout: TimeInterval = 15

    static func request(for credential: AccountCredential) -> URLRequest? {
        let key = credential.key
        guard AccountCredential.isValidKey(key) else { return nil }
        let endpoint = credential.region?.quotaEndpoint ?? URL(string: "https://api.deepseek.com/user/balance")!
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = timeout

        return request
    }

    static func fetch(_ credential: AccountCredential) async -> Data? {
        guard let request = request(for: credential) else { return nil }
        // The key must only ever reach the configured endpoint: no cookies, no cache,
        // and a delegate that refuses redirects so the header is never forwarded.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration, delegate: RedirectRefusingDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.url == request.url, http.expectedContentLength <= maximumResponseBytes else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < maximumResponseBytes else { return nil }
                data.append(byte)
            }
            return data
        } catch {
            return nil
        }
    }

    private final class RedirectRefusingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
