import Foundation
import Testing
@testable import ClubhouseTransport

/// Answers from the URL: `/<declared length, or "none">/<chunk size>/<chunk count>`, `/redirect`, or `/stall`.
private final class ScriptedDownloadServer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let client else { return }
        let parts = url.pathComponents.dropFirst()
        func respond(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        switch parts.first {
        case "stall": return
        case "redirect":
            let target = URL(string: "https://elsewhere.test/none/1/1")!
            let response = respond(302, ["Location": target.absoluteString])
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        default:
            let numbers = parts.map { Int($0) }
            let headers = numbers[0].map { ["Content-Length": String($0)] } ?? [:]
            client.urlProtocol(self, didReceive: respond(200, headers), cacheStoragePolicy: .notAllowed)
            for _ in 0..<numbers[2]! { client.urlProtocol(self, didLoad: Data(repeating: 7, count: numbers[1]!)) }
        }
        client.urlProtocolDidFinishLoading(self)
    }
}

private final class RefusesRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
}

@Suite struct BoundedDownloadTests {
    private func download(_ path: String, limit: Int = 100,
                          wantsBody: @escaping @Sendable (HTTPURLResponse) throws -> Bool = { _ in true }) async throws -> (Data, HTTPURLResponse) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedDownloadServer.self]
        let session = URLSession(configuration: configuration, delegate: RefusesRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://download.test/\(path)"))
        return try await AnnexBoundedDownload(maximumBytes: limit, wantsBody: wantsBody).perform(URLRequest(url: url), in: session)
    }

    @Test(arguments: ["100/100/1", "none/25/4", "none/1/100", "none/1/0"])
    func bodiesUpToTheLimitArriveWhole(_ path: String) async throws {
        let parts = path.split(separator: "/")
        let count = try #require(Int(parts[1])) * #require(Int(parts[2]))
        let (body, response) = try await download(path)
        #expect(body == Data(repeating: 7, count: count))
        #expect(response.statusCode == 200)
    }

    /// The limit holds whether the length is declared, missing, or declared too low.
    @Test(arguments: ["101/1/101", "none/101/1", "none/30/4", "10/101/1"])
    func bodiesOverTheLimitAreRefused(_ path: String) async {
        await #expect(throws: AnnexTransportError.responseTooLarge) { try await download(path) }
    }

    @Test func theResponseCanDeclineTheBody() async throws {
        let (body, response) = try await download("none/500/1") { _ in false }
        #expect(body.isEmpty && response.statusCode == 200)
        struct Unsupported: Error {}
        await #expect(throws: Unsupported.self) { try await download("500/500/1") { _ in throw Unsupported() } }
    }

    /// Exporting and Markdown images rely on this: the download has no redirect method of its own.
    @Test func theSessionDelegateStillDecidesRedirects() async throws {
        let (_, response) = try await download("redirect")
        #expect(response.statusCode == 302)
        #expect(response.url?.host() == "download.test")
    }

    @Test func cancellingStopsAStalledDownload() async {
        let pending = Task { try await download("stall") }
        try? await Task.sleep(for: .milliseconds(20))
        pending.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
    }
}
