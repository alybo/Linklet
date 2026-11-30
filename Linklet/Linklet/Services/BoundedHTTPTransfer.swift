import Foundation

enum BoundedHTTPTransfer {
    enum Failure: Error, Equatable {
        case invalidResponse
        case bodyTooLarge
    }

    static func fetch(_ request: URLRequest, configuration: URLSessionConfiguration, limit: Int,
                      requiredHost: String? = nil, acceptsStatus: @escaping @Sendable (Int) -> Bool
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        guard let url = request.url,
              allows(url, requiresHTTPS: requiredHost != nil, requiredHost: requiredHost) else { throw Failure.invalidResponse }
        let stream = AsyncThrowingStream<(Data, HTTPURLResponse), Error> { result in
            let receiver = Receiver(limit: limit, requiredHost: requiredHost, acceptsStatus: acceptsStatus, result: result)
            let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
            result.onTermination = { _ in session.invalidateAndCancel() }
            session.dataTask(with: request).resume()
        }
        var iterator = stream.makeAsyncIterator()
        guard let response = try await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return response
    }

    private static func allows(_ url: URL, requiresHTTPS: Bool, requiredHost: String?) -> Bool {
        guard URLPolicy.canPreview(url), let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil,
              !requiresHTTPS || url.scheme?.lowercased() == "https" else { return false }
        return requiredHost == nil || host == requiredHost?.lowercased()
    }

    // URLSession delivers callbacks serially on its default delegate queue.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let limit: Int
        let requiredHost: String?
        let acceptsStatus: @Sendable (Int) -> Bool
        let result: AsyncThrowingStream<(Data, HTTPURLResponse), Error>.Continuation
        private var response: HTTPURLResponse?
        private var body = Data()
        private var redirects = 0

        init(limit: Int, requiredHost: String?, acceptsStatus: @escaping @Sendable (Int) -> Bool,
             result: AsyncThrowingStream<(Data, HTTPURLResponse), Error>.Continuation) {
            self.limit = limit
            self.requiredHost = requiredHost
            self.acceptsStatus = acceptsStatus
            self.result = result
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            redirects += 1
            guard let url = request.url, redirects <= 5,
                  allows(url, requiresHTTPS: response.url?.scheme?.lowercased() == "https", requiredHost: requiredHost) else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let response = response as? HTTPURLResponse, acceptsStatus(response.statusCode),
                  let url = response.url, allows(url, requiresHTTPS: dataTask.originalRequest?.url?.scheme?.lowercased() == "https",
                                                 requiredHost: requiredHost) else {
                completionHandler(.cancel)
                result.finish(throwing: Failure.invalidResponse)
                return
            }
            let declaredLength = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init) ?? -1
            guard response.statusCode == 304 || max(declaredLength, response.expectedContentLength) <= Int64(limit) else {
                completionHandler(.cancel)
                result.finish(throwing: Failure.bodyTooLarge)
                return
            }
            self.response = response
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard data.count <= limit - body.count else {
                result.finish(throwing: Failure.bodyTooLarge)
                dataTask.cancel()
                return
            }
            body.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                result.finish(throwing: error)
            } else if let response {
                result.yield((body, response))
                result.finish()
            } else {
                result.finish(throwing: Failure.invalidResponse)
            }
        }
    }
}
