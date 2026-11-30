import Foundation

/// Usage requests use an ephemeral session and never forward credentials to redirects.
final class QuotaHTTP: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static func send(_ request: URLRequest, loopback: Bool = false) throws -> (Data, Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        if loopback {
            configuration.connectionProxyDictionary = [
                "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
            ]
        }
        let session = URLSession(configuration: configuration, delegate: QuotaHTTP(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let response = Response()
        let ready = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, result, _ in
            response.lock.lock()
            if let data, data.count < 1_048_576, let result = result as? HTTPURLResponse {
                response.value = (data, result.statusCode)
            }
            response.lock.unlock()
            ready.signal()
        }
        task.resume()
        let timeout = loopback ? request.timeoutInterval : 12
        guard ready.wait(timeout: .now() + timeout) == .success else { throw URLError(.timedOut) }
        response.lock.lock()
        defer { response.lock.unlock() }
        guard let value = response.value else { throw URLError(.badServerResponse) }
        return value
    }

    private final class Response: @unchecked Sendable {
        let lock = NSLock()
        var value: (Data, Int)?
    }
}
