import Foundation

/// One session for every request the app makes: nothing cached, no cookies, redirects left to the caller, and
/// a count of bytes as they go out and come in.
final class HTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = HTTP()

    private var session: URLSession!
    private let lock = NSLock()
    private var states: [Int: State] = [:]

    private final class State {
        var data = Data()
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var onSent: ((Int64) -> Void)?
        var onReceived: ((Int64) -> Void)?
        /// A 401 the session was told not to answer.
        var refusal: HTTPURLResponse?
    }

    override init() {
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpMaximumConnectionsPerHost = 12
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 24 * 3600
        configuration.waitsForConnectivity = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "dotbucket.http"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// Sends a request and gives back the whole answer. `onSent` and `onReceived` are told each new run of
    /// bytes as it moves, from a background queue.
    func send(_ request: URLRequest, body: Data? = nil, onSent: ((Int64) -> Void)? = nil, onReceived: ((Int64) -> Void)? = nil) async throws -> (Data, HTTPURLResponse) {
        let task: URLSessionDataTask
        if let body, request.httpMethod != "GET", request.httpMethod != "HEAD" {
            task = session.uploadTask(with: request, from: body)
        } else {
            task = session.dataTask(with: request)
        }
        return try await run(task, onSent: onSent, onReceived: onReceived)
    }

    /// Sends a request whose body is a file, read from disk as it goes and never held in memory whole.
    func send(_ request: URLRequest, file: URL, onSent: ((Int64) -> Void)? = nil, onReceived: ((Int64) -> Void)? = nil) async throws -> (Data, HTTPURLResponse) {
        try await run(session.uploadTask(with: request, fromFile: file), onSent: onSent, onReceived: onReceived)
    }

    private func run(_ task: URLSessionTask, onSent: ((Int64) -> Void)?, onReceived: ((Int64) -> Void)?) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let state = State()
                state.continuation = continuation
                state.onSent = onSent
                state.onReceived = onReceived
                lock.lock()
                states[task.taskIdentifier] = state
                lock.unlock()
                if Task.isCancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func state(_ task: URLSessionTask) -> State? {
        lock.lock(); defer { lock.unlock() }
        return states[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        state(task)?.onSent?(bytesSent)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let state = state(dataTask) else { return }
        state.data.append(data)
        state.onReceived?(Int64(data.count))
    }

    /// A redirect is an answer like any other: a request signed for one host cannot simply be sent to another.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    /// A server that asks who is calling (401) gets no answer from the session, which has none and would only
    /// send the same request a second time. The refusal goes back to the caller as the answer it is.
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let asksWho = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodNegotiate].contains(space.authenticationMethod)
        guard asksWho, !space.isProxy(), let refusal = challenge.failureResponse as? HTTPURLResponse, let state = state(task) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        state.refusal = refusal
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let state = states.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let state, let continuation = state.continuation else { return }
        if let refusal = state.refusal {
            continuation.resume(returning: (state.data, refusal))
        } else if let error {
            if (error as NSError).code == NSURLErrorCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                continuation.resume(throwing: error)
            }
        } else if let response = task.response as? HTTPURLResponse {
            continuation.resume(returning: (state.data, response))
        } else {
            continuation.resume(throwing: URLError(.badServerResponse))
        }
    }
}
