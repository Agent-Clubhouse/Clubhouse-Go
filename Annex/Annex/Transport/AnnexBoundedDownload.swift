import Foundation

/// Reads one response body in the chunks URLSession delivers, checking the limit before every append, so a body
/// without a Content-Length is bounded too. It is the task's own delegate on the given session; anything it
/// doesn't implement, such as redirects and authentication, still goes to that session's delegate.
nonisolated public class AnnexBoundedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maximumBytes: Int
    private let wantsBody: @Sendable (HTTPURLResponse) throws -> Bool
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var task: URLSessionDataTask?
    private var response: HTTPURLResponse?
    private var body = Data()
    private var finished = false

    /// `wantsBody` sees the response first: false finishes with an empty body, and an error fails the download.
    public init(maximumBytes: Int, wantsBody: @escaping @Sendable (HTTPURLResponse) throws -> Bool = { _ in true }) {
        self.maximumBytes = maximumBytes; self.wantsBody = wantsBody
    }

    /// Call once. Cancelling the caller cancels the request and throws `CancellationError`.
    public func perform(_ request: URLRequest, in session: URLSession) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = self
                let start = lock.withLock {
                    guard !finished else { return false }
                    self.continuation = continuation; self.task = task
                    return true
                }
                if start { task.resume() }
                else { task.cancel(); continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: { finish(.failure(CancellationError())) }
    }

    /// The first result wins. The request is stopped unless it already completed.
    private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
        let (continuation, task) = lock.withLock { () -> (CheckedContinuation<(Data, HTTPURLResponse), Error>?, URLSessionDataTask?) in
            guard !finished else { return (nil, nil) }
            finished = true
            defer { self.continuation = nil; self.task = nil; body = Data() }
            return (self.continuation, self.task)
        }
        task?.cancel()
        continuation?.resume(with: result)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let response = response as? HTTPURLResponse else { throw AnnexTransportError.malformedResponse }
            guard try wantsBody(response) else {
                completionHandler(.cancel); finish(.success((Data(), response))); return
            }
            guard response.expectedContentLength <= maximumBytes else { throw AnnexTransportError.responseTooLarge }
            lock.withLock { self.response = response }
            completionHandler(.allow)
        } catch {
            completionHandler(.cancel); finish(.failure(error))
        }
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overLimit = lock.withLock {
            guard !finished else { return false }
            guard data.count <= maximumBytes - body.count else { return true }
            body.append(data)
            return false
        }
        if overLimit { finish(.failure(AnnexTransportError.responseTooLarge)) }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { finish(.failure(error)); return }
        finish(lock.withLock {
            response.map { .success((body, $0)) } ?? .failure(AnnexTransportError.malformedResponse)
        })
    }
}

/// A download that checks the pinned host, and reports its timing, through the request's own delegate.
nonisolated final class AnnexPinnedDownload: AnnexBoundedDownload, @unchecked Sendable {
    private let trust: AnnexPinnedSessionDelegate
    init(trust: AnnexPinnedSessionDelegate, maximumBytes: Int) { self.trust = trust; super.init(maximumBytes: maximumBytes) }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await trust.urlSession(session, didReceive: challenge)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        await trust.urlSession(session, task: task, didReceive: challenge)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        trust.urlSession(session, task: task, didFinishCollecting: metrics)
    }
}
