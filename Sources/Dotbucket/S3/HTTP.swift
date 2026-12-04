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
        return try await withTaskCancellationHandler {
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

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let state = states.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let state, let continuation = state.continuation else { return }
        if let error {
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
