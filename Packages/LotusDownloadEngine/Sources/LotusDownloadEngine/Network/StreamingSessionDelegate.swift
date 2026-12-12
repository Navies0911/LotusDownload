import Foundation

/// Per-task callback handler registered on a multiplexed streaming URLSession.
final class StreamingTaskHandler: @unchecked Sendable {
    let originalHeaders: [String: String]
    let rangeHeader: String?
    let ifRangeHeader: String?
    let onResponse: @Sendable (HTTPURLResponse, URL) -> URLSession.ResponseDisposition
    let onData: @Sendable (Data) -> Bool // return false to cancel task immediately
    let onComplete: @Sendable (Error?) -> Void

    init(
        originalHeaders: [String: String],
        rangeHeader: String?,
        ifRangeHeader: String?,
        onResponse: @escaping @Sendable (HTTPURLResponse, URL) -> URLSession.ResponseDisposition,
        onData: @escaping @Sendable (Data) -> Bool,
        onComplete: @escaping @Sendable (Error?) -> Void
    ) {
        self.originalHeaders = originalHeaders
        self.rangeHeader = rangeHeader
        self.ifRangeHeader = ifRangeHeader
        self.onResponse = onResponse
        self.onData = onData
        self.onComplete = onComplete
    }
}

/// Multiplexes concurrent streaming URLSessionDataTasks with natural TCP backpressure.
/// Data callbacks execute on a concurrent OperationQueue rather than the main thread,
/// letting workers flush chunks directly to POSIX `pwrite` without unbounded memory queues.
final class StreamingSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [Int: StreamingTaskHandler] = [:]

    func register(taskIdentifier: Int, handler: StreamingTaskHandler) {
        lock.lock()
        handlers[taskIdentifier] = handler
        lock.unlock()
    }

    func unregister(taskIdentifier: Int) {
        lock.lock()
        handlers.removeValue(forKey: taskIdentifier)
        lock.unlock()
    }

    private func handler(for taskIdentifier: Int) -> StreamingTaskHandler? {
        lock.lock()
        defer { lock.unlock() }
        return handlers[taskIdentifier]
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let handler = handler(for: task.taskIdentifier) else {
            completionHandler(request)
            return
        }

        var redirected = request
        let originalHost = task.originalRequest?.url?.host?.lowercased()
        let newHost = redirected.url?.host?.lowercased()
        let isSameHost = (originalHost != nil && originalHost == newHost)

        for (key, value) in handler.originalHeaders {
            let lower = key.lowercased()
            if (lower == "authorization" || lower == "cookie") && !isSameHost {
                continue
            }
            if redirected.value(forHTTPHeaderField: key) == nil {
                redirected.setValue(value, forHTTPHeaderField: key)
            }
        }
        if let rangeHeader = handler.rangeHeader, redirected.value(forHTTPHeaderField: "Range") == nil {
            redirected.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }
        if let ifRangeHeader = handler.ifRangeHeader, redirected.value(forHTTPHeaderField: "If-Range") == nil {
            redirected.setValue(ifRangeHeader, forHTTPHeaderField: "If-Range")
        }
        if redirected.value(forHTTPHeaderField: "Accept-Encoding") == nil {
            redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        completionHandler(redirected)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let handler = handler(for: dataTask.taskIdentifier) else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        let finalURL = response.url ?? dataTask.currentRequest?.url ?? dataTask.originalRequest?.url ?? URL(string: "about:blank")!
        let disposition = handler.onResponse(http, finalURL)
        completionHandler(disposition)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let handler = handler(for: dataTask.taskIdentifier) else {
            dataTask.cancel()
            return
        }
        let shouldContinue = handler.onData(data)
        if !shouldContinue {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let handler = handlers.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        handler?.onComplete(error)
    }
}
