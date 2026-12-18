import Foundation
@testable import ReosSDK

/// Answers every request of a session built with it, from a handler the test
/// sets. Records each request with its body, and how many were in flight at
/// once per path (the identity queue must never overlap).
final class StubURLProtocol: URLProtocol {
    struct Recorded {
        let path: String
        let method: String
        let headers: [String: String]
        let body: Data

        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        }
    }

    enum Reply {
        case json(Int, Any, headers: [String: String] = [:])
        case raw(Int, Data, headers: [String: String] = [:])
        case failure(URLError.Code)
    }

    typealias Handler = (Recorded) -> (reply: Reply, delay: TimeInterval)

    private static let state = Locked(State())

    private struct State {
        var handler: Handler = { _ in (.failure(.notConnectedToInternet), 0) }
        var requests: [Recorded] = []
        var inFlight: [String: Int] = [:]
        var maxInFlight: [String: Int] = [:]
        var overlapIdentityQueue = 0
        var identityInFlight = 0
    }

    static func reset(_ handler: @escaping Handler) {
        state.write { $0 = State(); $0.handler = handler }
    }

    static func setHandler(_ handler: @escaping Handler) {
        state.write { $0.handler = handler }
    }

    static var requests: [Recorded] { state.read { $0.requests } }
    static func requests(_ path: String) -> [Recorded] { requests.filter { $0.path.hasSuffix(path) } }
    /// Times an init or identify started while another was in flight.
    static var identityQueueOverlaps: Int { state.read { $0.overlapIdentityQueue } }

    static func session() -> URLSession { APIClient.makeSession(protocolClasses: [StubURLProtocol.self]) }

    private var cancelled = Locked(false)

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let recorded = Recorded(
            path: request.url?.path ?? "",
            method: request.httpMethod ?? "",
            headers: request.allHTTPHeaderFields ?? [:],
            body: Self.body(of: request)
        )
        let isIdentityCall = recorded.path.hasSuffix("/init") || recorded.path.hasSuffix("/identify")
        let handler: Handler = Self.state.write { s in
            s.requests.append(recorded)
            s.inFlight[recorded.path, default: 0] += 1
            s.maxInFlight[recorded.path] = max(s.maxInFlight[recorded.path] ?? 0, s.inFlight[recorded.path] ?? 0)
            if isIdentityCall {
                if s.identityInFlight > 0 { s.overlapIdentityQueue += 1 }
                s.identityInFlight += 1
            }
            return s.handler
        }
        let (reply, delay) = handler(recorded)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            Self.state.write { s in
                s.inFlight[recorded.path, default: 1] -= 1
                if isIdentityCall { s.identityInFlight -= 1 }
            }
            guard !self.cancelled.read({ $0 }) else { return }
            self.deliver(reply)
        }
    }

    override func stopLoading() {
        cancelled.write { $0 = true }
    }

    private func deliver(_ reply: Reply) {
        guard let url = request.url else { return }
        switch reply {
        case let .failure(code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case let .json(status, object, headers):
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            respond(url: url, status: status, data: data, headers: headers.merging(["Content-Type": "application/json"]) { a, _ in a })
        case let .raw(status, data, headers):
            respond(url: url, status: status, data: data, headers: headers)
        }
    }

    private func respond(url: URL, status: Int, data: Data, headers: [String: String]) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
