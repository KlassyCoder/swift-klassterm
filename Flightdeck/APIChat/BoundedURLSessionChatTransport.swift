import Foundation

nonisolated enum APIChatRedirectPolicy {
    static func permits(from original: URL, to redirected: URL) -> Bool {
        guard let original = URLComponents(url: original, resolvingAgainstBaseURL: false),
              let redirected = URLComponents(url: redirected, resolvingAgainstBaseURL: false),
              original.scheme?.lowercased() == redirected.scheme?.lowercased(),
              original.host?.lowercased() == redirected.host?.lowercased() else { return false }
        return effectivePort(original) == effectivePort(redirected)
    }

    private static func effectivePort(_ components: URLComponents) -> Int? {
        if let port = components.port { return port }
        switch components.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

nonisolated enum APIChatTransportError: Error, Equatable, Sendable {
    case responseTooLarge
    case redirectRefused
    case invalidResponse
}

nonisolated struct BoundedURLSessionChatTransport: APIChatTransport {
    private let configuration: URLSessionConfiguration
    private let beforeTaskInstallation: @Sendable () async -> Void

    init(
        configuration: URLSessionConfiguration = .ephemeral,
        beforeTaskInstallation: @escaping @Sendable () async -> Void = {}
    ) {
        self.configuration = configuration
        self.beforeTaskInstallation = beforeTaskInstallation
    }

    static func callConfiguration(
        from base: URLSessionConfiguration,
        timeoutSeconds: TimeInterval
    ) -> URLSessionConfiguration? {
        guard timeoutSeconds.isFinite, timeoutSeconds > 0,
              let copy = base.copy() as? URLSessionConfiguration else { return nil }
        copy.timeoutIntervalForRequest = timeoutSeconds
        copy.timeoutIntervalForResource = timeoutSeconds
        return copy
    }

    func perform(
        _ request: URLRequest,
        responseByteLimit: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> APIChatHTTPResponse {
        guard let callConfiguration = Self.callConfiguration(from: configuration, timeoutSeconds: timeoutSeconds) else {
            throw APIChatTransportError.invalidResponse
        }
        let delegate = APIChatResponseDelegate(byteLimit: responseByteLimit)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: callConfiguration, delegate: delegate, delegateQueue: queue)
        delegate.setSession(session)
        return try await withTaskCancellationHandler {
            await beforeTaskInstallation()
            return try await withCheckedThrowingContinuation { continuation in
                delegate.install(continuation: continuation, task: session.dataTask(with: request))
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

final class APIChatResponseDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let byteLimit: Int
    private var data = Data()
    private var response: HTTPURLResponse?
    private var terminalError: APIChatTransportError?
    private var finished = false
    private var cancellationRequested = false
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<APIChatHTTPResponse, Error>?

    init(byteLimit: Int) {
        self.byteLimit = byteLimit
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let task = task
        lock.unlock()
        task?.cancel()
    }

    func setSession(_ session: URLSession) {
        lock.lock()
        self.session = session
        lock.unlock()
    }

    func install(continuation: CheckedContinuation<APIChatHTTPResponse, Error>, task: URLSessionDataTask) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        if cancellationRequested {
            finished = true
            lock.unlock()
            task.cancel()
            session?.invalidateAndCancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        self.task = task
        task.resume()
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let originalURL = task.originalRequest?.url,
              let redirected = request.url,
              APIChatRedirectPolicy.permits(from: originalURL, to: redirected) else {
            lock.lock()
            terminalError = .redirectRefused
            lock.unlock()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        self.response = response as? HTTPURLResponse
        let valid = self.response != nil
        if !valid { terminalError = .invalidResponse }
        lock.unlock()
        completionHandler(valid ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        guard case .accepted = CheckedByteBudget.adding(current: data.count, increment: chunk.count, limit: byteLimit) else {
            terminalError = .responseTooLarge
            dataTask.cancel()
            lock.unlock()
            return
        }
        data.append(chunk)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        let terminalError = terminalError
        let response = response
        let data = data
        lock.unlock()
        session.invalidateAndCancel()
        if let terminalError { continuation?.resume(throwing: terminalError) }
        else if let error { continuation?.resume(throwing: error) }
        else if let response { continuation?.resume(returning: APIChatHTTPResponse(statusCode: response.statusCode, data: data)) }
        else { continuation?.resume(throwing: APIChatTransportError.invalidResponse) }
    }
}
