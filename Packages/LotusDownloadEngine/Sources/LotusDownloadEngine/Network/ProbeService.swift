import Foundation

/// Outcome of probing a remote HTTP/HTTPS resource for Range capability and metadata.
public struct ProbeResult: Sendable, Equatable {
    public let finalURL: URL
    public let statusCode: Int
    public let supportsRange: Bool
    public let totalBytes: Int64?
    public let etag: String?
    public let lastModified: String?
    public let suggestedFilename: String
    public let mimeType: String?
    public let isEmptyFile: Bool
    public let retryAfterSeconds: TimeInterval?

    public init(
        finalURL: URL,
        statusCode: Int,
        supportsRange: Bool,
        totalBytes: Int64?,
        etag: String?,
        lastModified: String?,
        suggestedFilename: String,
        mimeType: String?,
        isEmptyFile: Bool,
        retryAfterSeconds: TimeInterval?
    ) {
        self.finalURL = finalURL
        self.statusCode = statusCode
        self.supportsRange = supportsRange
        self.totalBytes = totalBytes
        self.etag = etag
        self.lastModified = lastModified
        self.suggestedFilename = suggestedFilename
        self.mimeType = mimeType
        self.isEmptyFile = isEmptyFile
        self.retryAfterSeconds = retryAfterSeconds
    }
}

/// Probes remote servers using a real `GET Range: bytes=0-0` request (cancelling body stream immediately upon receiving headers)
/// to accurately detect Range support, redirects, file length, ETag, and Last-Modified.
public final class ProbeService: Sendable {
    private let logger: DiagnosticLogger

    public init(logger: DiagnosticLogger) {
        self.logger = logger
    }

    public func probe(
        url: URL,
        options: DownloadRequestOptions,
        configuration: DownloadEngineConfiguration,
        taskID: UUID? = nil
    ) async throws -> ProbeResult {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw DownloadError.invalidURL(url.absoluteString)
        }

        let probeResponse = try await performHeaderOnlyGET(
            url: url,
            rangeHeader: "bytes=0-0",
            options: options,
            configuration: configuration,
            taskID: taskID
        )

        let status = probeResponse.httpResponse.statusCode
        let finalURL = probeResponse.finalURL
        let etag = HTTPHeaderParser.headerValue("ETag", in: probeResponse.httpResponse)
        let lastModified = HTTPHeaderParser.headerValue("Last-Modified", in: probeResponse.httpResponse)
        let contentDisposition = HTTPHeaderParser.headerValue("Content-Disposition", in: probeResponse.httpResponse)
        let mimeType = probeResponse.httpResponse.mimeType
        let retryAfter = HTTPHeaderParser.parseRetryAfter(
            HTTPHeaderParser.headerValue("Retry-After", in: probeResponse.httpResponse)
        )
        let filename = HTTPHeaderParser.resolveFilename(
            suggested: options.suggestedFileName,
            contentDisposition: contentDisposition,
            finalURL: finalURL
        )

        switch status {
        case 206:
            let contentRangeRaw = HTTPHeaderParser.headerValue("Content-Range", in: probeResponse.httpResponse)
            if let cr = HTTPHeaderParser.parseContentRange(contentRangeRaw),
               cr.start == 0, cr.end == 0, let total = cr.totalLength {
                logger.log(
                    .info,
                    category: "Probe",
                    "Range probe succeeded (206): total=\(total) bytes, ETag=\(etag ?? "none"), finalURL=\(finalURL.absoluteString)",
                    taskID: taskID
                )
                return ProbeResult(
                    finalURL: finalURL,
                    statusCode: status,
                    supportsRange: total > 0,
                    totalBytes: total,
                    etag: etag,
                    lastModified: lastModified,
                    suggestedFilename: filename,
                    mimeType: mimeType,
                    isEmptyFile: total == 0,
                    retryAfterSeconds: nil
                )
            } else {
                // Server returned 206 with missing/wildcard total length; downgrade safely to single connection.
                logger.log(
                    .warning,
                    category: "Probe",
                    "Server returned 206 with non-deterministic Content-Range (\(contentRangeRaw ?? "nil")); downgrading to single stream.",
                    taskID: taskID
                )
                let length = HTTPHeaderParser.parseContentLength(
                    HTTPHeaderParser.headerValue("Content-Length", in: probeResponse.httpResponse)
                )
                return ProbeResult(
                    finalURL: finalURL,
                    statusCode: status,
                    supportsRange: false,
                    totalBytes: length,
                    etag: etag,
                    lastModified: lastModified,
                    suggestedFilename: filename,
                    mimeType: mimeType,
                    isEmptyFile: length == 0,
                    retryAfterSeconds: nil
                )
            }

        case 200:
            let contentLength = HTTPHeaderParser.parseContentLength(
                HTTPHeaderParser.headerValue("Content-Length", in: probeResponse.httpResponse)
            )
            logger.log(
                .info,
                category: "Probe",
                "Server ignored Range header (200 OK): downgrading to single connection, Content-Length=\(contentLength.map(String.init) ?? "unknown")",
                taskID: taskID
            )
            return ProbeResult(
                finalURL: finalURL,
                statusCode: status,
                supportsRange: false,
                totalBytes: contentLength,
                etag: etag,
                lastModified: lastModified,
                suggestedFilename: filename,
                mimeType: mimeType,
                isEmptyFile: contentLength == 0,
                retryAfterSeconds: nil
            )

        case 416:
            let contentRangeRaw = HTTPHeaderParser.headerValue("Content-Range", in: probeResponse.httpResponse)
            if let cr = HTTPHeaderParser.parseContentRange(contentRangeRaw), cr.totalLength == 0 {
                logger.log(.info, category: "Probe", "Detected valid 0-byte empty file via 416 Content-Range: bytes */0", taskID: taskID)
                return ProbeResult(
                    finalURL: finalURL,
                    statusCode: status,
                    supportsRange: false,
                    totalBytes: 0,
                    etag: etag,
                    lastModified: lastModified,
                    suggestedFilename: filename,
                    mimeType: mimeType,
                    isEmptyFile: true,
                    retryAfterSeconds: nil
                )
            }
            // Retry without Range in case server rejects Range: bytes=0-0 specifically
            logger.log(.warning, category: "Probe", "Received 416 on Range probe; retrying plain GET probe without Range", taskID: taskID)
            let fallback = try await performHeaderOnlyGET(
                url: finalURL,
                rangeHeader: nil,
                options: options,
                configuration: configuration,
                taskID: taskID
            )
            let fbStatus = fallback.httpResponse.statusCode
            guard (200..<300).contains(fbStatus) else {
                let fbRetry = HTTPHeaderParser.parseRetryAfter(
                    HTTPHeaderParser.headerValue("Retry-After", in: fallback.httpResponse)
                )
                throw DownloadError.httpStatusError(
                    statusCode: fbStatus,
                    retryAfterSeconds: fbRetry,
                    message: HTTPURLResponse.localizedString(forStatusCode: fbStatus)
                )
            }
            let fbLen = HTTPHeaderParser.parseContentLength(
                HTTPHeaderParser.headerValue("Content-Length", in: fallback.httpResponse)
            )
            let fbName = HTTPHeaderParser.resolveFilename(
                suggested: options.suggestedFileName,
                contentDisposition: HTTPHeaderParser.headerValue("Content-Disposition", in: fallback.httpResponse),
                finalURL: fallback.finalURL
            )
            return ProbeResult(
                finalURL: fallback.finalURL,
                statusCode: fbStatus,
                supportsRange: false,
                totalBytes: fbLen,
                etag: HTTPHeaderParser.headerValue("ETag", in: fallback.httpResponse),
                lastModified: HTTPHeaderParser.headerValue("Last-Modified", in: fallback.httpResponse),
                suggestedFilename: fbName,
                mimeType: fallback.httpResponse.mimeType,
                isEmptyFile: fbLen == 0,
                retryAfterSeconds: nil
            )

        default:
            throw DownloadError.httpStatusError(
                statusCode: status,
                retryAfterSeconds: retryAfter,
                message: HTTPURLResponse.localizedString(forStatusCode: status)
            )
        }
    }

    private struct RawHeaderResponse: @unchecked Sendable {
        let httpResponse: HTTPURLResponse
        let finalURL: URL
    }

    private func performHeaderOnlyGET(
        url: URL,
        rangeHeader: String?,
        options: DownloadRequestOptions,
        configuration: DownloadEngineConfiguration,
        taskID: UUID?
    ) async throws -> RawHeaderResponse {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: configuration.requestTimeoutSeconds)
        request.httpMethod = "GET"
        let headers = options.resolvedHeaders(defaultUserAgent: configuration.defaultUserAgent)
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if request.value(forHTTPHeaderField: "Accept-Encoding") == nil {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        if let rangeHeader {
            request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = configuration.requestTimeoutSeconds
        sessionConfig.timeoutIntervalForResource = configuration.requestTimeoutSeconds * 2
        sessionConfig.allowsCellularAccess = configuration.allowCellular && !configuration.wifiOnly
        sessionConfig.allowsExpensiveNetworkAccess = configuration.allowCellular && !configuration.wifiOnly
        sessionConfig.urlCache = nil
        sessionConfig.httpShouldSetCookies = true
        sessionConfig.httpCookieAcceptPolicy = .always

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = ProbeSessionDelegate(
                    originalHeaders: headers,
                    rangeHeader: rangeHeader,
                    continuation: continuation
                )
                let session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
                delegate.attach(session: session)
                let dataTask = session.dataTask(with: request)
                delegate.attach(task: dataTask)
                dataTask.resume()
            }
        } onCancel: {
            // Cancellation propagates cleanly via Task.isCancelled checks in callers.
        }
    }

    private final class ProbeSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let originalHeaders: [String: String]
        private let rangeHeader: String?
        private var continuation: CheckedContinuation<RawHeaderResponse, Error>?
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var resolved = false

        init(
            originalHeaders: [String: String],
            rangeHeader: String?,
            continuation: CheckedContinuation<RawHeaderResponse, Error>
        ) {
            self.originalHeaders = originalHeaders
            self.rangeHeader = rangeHeader
            self.continuation = continuation
        }

        func attach(session: URLSession) {
            lock.lock()
            self.session = session
            lock.unlock()
        }

        func attach(task: URLSessionDataTask) {
            lock.lock()
            self.task = task
            lock.unlock()
        }

        private func finish(_ result: Result<RawHeaderResponse, Error>) {
            lock.lock()
            guard !resolved, let cont = continuation else {
                lock.unlock()
                return
            }
            resolved = true
            continuation = nil
            let s = session
            session = nil
            task = nil
            lock.unlock()

            s?.invalidateAndCancel()
            cont.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            var redirected = request
            let originalHost = task.originalRequest?.url?.host?.lowercased()
            let newHost = redirected.url?.host?.lowercased()
            let isSameHost = (originalHost != nil && originalHost == newHost)

            for (key, value) in originalHeaders {
                let lower = key.lowercased()
                // Avoid leaking Authorization across different origins; preserve safe headers and Range.
                if (lower == "authorization" || lower == "cookie") && !isSameHost {
                    continue
                }
                if redirected.value(forHTTPHeaderField: key) == nil {
                    redirected.setValue(value, forHTTPHeaderField: key)
                }
            }
            if let rangeHeader, redirected.value(forHTTPHeaderField: "Range") == nil {
                redirected.setValue(rangeHeader, forHTTPHeaderField: "Range")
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
            defer { completionHandler(.cancel) }
            guard let http = response as? HTTPURLResponse, let finalURL = response.url ?? dataTask.currentRequest?.url else {
                finish(.failure(DownloadError.unknown("Non-HTTP response received during probe.")))
                return
            }
            finish(.success(RawHeaderResponse(httpResponse: http, finalURL: finalURL)))
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let error else { return }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                finish(.failure(DownloadError.cancelled))
                return
            }
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
                finish(.failure(DownloadError.timeout(error.localizedDescription)))
                return
            }
            if nsError.domain == NSURLErrorDomain &&
                (nsError.code == NSURLErrorNotConnectedToInternet || nsError.code == NSURLErrorNetworkConnectionLost) {
                finish(.failure(DownloadError.networkUnavailable))
                return
            }
            finish(.failure(DownloadError.unknown(error.localizedDescription)))
        }
    }
}
