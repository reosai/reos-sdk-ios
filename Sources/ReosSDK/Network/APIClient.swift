import Foundation

/// Why a REST call failed.
enum APIFailure: Error, Equatable {
    /// No HTTP response: offline, timeout, TLS.
    case network
    /// The caller cancelled it (reset).
    case cancelled
    /// An HTTP error. `code` is the envelope's `error.code` when there is one.
    case http(status: Int, code: String?, retryAfter: TimeInterval?)
    /// A 200 whose body is not the documented shape.
    case invalidResponse

    var code: String? {
        if case let .http(_, code, _) = self { return code }
        return nil
    }

    var status: Int? {
        if case let .http(status, _, _) = self { return status }
        return nil
    }

    /// Network errors and 5xx: worth one retry for `init`.
    var isTransient: Bool {
        switch self {
        case .network: return true
        case let .http(status, _, _): return status >= 500
        default: return false
        }
    }
}

/// Cancels the request it came from.
final class RequestHandle {
    private let cancelAction: () -> Void
    init(_ cancel: @escaping () -> Void) { cancelAction = cancel }
    func cancel() { cancelAction() }
}

/// POST + JSON for `/api/sdk/v1/*`. No retries here; callers own the policy.
final class APIClient {
    static let maxResponseBytes = 1 << 20

    let baseURL: URL
    private let session: URLSession
    private let callbackQueue: DispatchQueue
    private let sdkHeader: String

    init(baseURL: URL, session: URLSession, callbackQueue: DispatchQueue, sdkHeader: String = SDKInfo.headerValue()) {
        self.baseURL = baseURL
        self.session = session
        self.callbackQueue = callbackQueue
        self.sdkHeader = sdkHeader
    }

    /// The session the SDK uses for its own calls: no cookies, no cache,
    /// connect 10 s, total 20 s.
    static func makeSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.waitsForConnectivity = false
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protocolClasses { config.protocolClasses = protocolClasses + (config.protocolClasses ?? []) }
        return URLSession(configuration: config)
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    @discardableResult
    func post<Body: Encodable, Response: Decodable>(
        _ path: String,
        bearer: String,
        body: Body,
        as _: Response.Type,
        completion: @escaping (Result<Response, APIFailure>) -> Void
    ) -> RequestHandle {
        let url = baseURL.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(sdkHeader, forHTTPHeaderField: "X-Reos-Sdk")
        do {
            request.httpBody = try Self.encoder.encode(body)
        } catch {
            callbackQueue.async { completion(.failure(.invalidResponse)) }
            return RequestHandle {}
        }

        let queue = callbackQueue
        let task = session.dataTask(with: request) { data, response, error in
            let result: Result<Response, APIFailure> = Self.decode(data: data, response: response, error: error)
            queue.async { completion(result) }
        }
        task.resume()
        return RequestHandle { task.cancel() }
    }

    static func decode<Response: Decodable>(data: Data?, response: URLResponse?, error: Error?) -> Result<Response, APIFailure> {
        if let error = error as? URLError, error.code == .cancelled { return .failure(.cancelled) }
        guard error == nil, let http = response as? HTTPURLResponse else { return .failure(.network) }
        let body = data ?? Data()
        guard http.statusCode == 200 else {
            return .failure(.http(status: http.statusCode, code: errorCode(body), retryAfter: retryAfter(http)))
        }
        guard body.count <= maxResponseBytes, let value = try? JSONDecoder().decode(Response.self, from: body) else {
            return .failure(.invalidResponse)
        }
        return .success(value)
    }

    /// `{"error": {"code": ...}}`. The edge rate limiter's 429 body differs,
    /// which is fine: 429 is handled by status, never by code.
    private static func errorCode(_ body: Data) -> String? {
        guard body.count <= maxResponseBytes,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = object["error"] as? [String: Any],
              let code = error["code"] as? String
        else { return nil }
        return code
    }

    private static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After"),
              let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)), seconds.isFinite, seconds >= 0
        else { return nil }
        return min(seconds, 3600)
    }
}
