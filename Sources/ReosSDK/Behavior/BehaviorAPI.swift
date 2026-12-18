import Foundation

/// How a behavior call ended.
enum BehaviorAnswer: Equatable {
    /// 2xx; the JSON body when there was one (`{}` for 202 / 204).
    case ok([String: JSONValue])
    /// `200 { disabled: true }`: stop capture until the next `init`.
    case disabled
    /// 401 `invalid_token` / `token_expired`: a fresh session token, then once more.
    case tokenRefused
    /// 429: wait this many seconds.
    case rateLimited(TimeInterval)
    /// Any other 4xx: the status and the envelope's code.
    case refused(status: Int, code: String?)
    /// No answer, a 5xx or a body that is not JSON: worth a retry.
    case failed
}

/// The native form of `/api/sdk/v1/behavior/*`: `Authorization: Bearer`,
/// JSON `POST`s and raw `PUT`s, `200` / `202` / `204` answers. No retries
/// here; `ReplayRecorder` and `HeatmapCollector` own the policy.
final class BehaviorAPI {
    private let baseURL: URL
    private let session: URLSession
    private let sdkHeader: String
    private let callbackQueue: DispatchQueue

    init(baseURL: URL, session: URLSession, sdkHeader: String, callbackQueue: DispatchQueue) {
        self.baseURL = baseURL
        self.session = session
        self.sdkHeader = sdkHeader
        self.callbackQueue = callbackQueue
    }

    /// Uploads: connect 10 s, a chunk up to 512 KiB on a slow link 60 s.
    static func makeSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.waitsForConnectivity = false
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 2
        if let protocolClasses { config.protocolClasses = protocolClasses + (config.protocolClasses ?? []) }
        return URLSession(configuration: config)
    }

    func postJSON<Body: Encodable>(_ path: String, bearer: String, body: Body, completion: @escaping (BehaviorAnswer) -> Void) {
        guard let data = try? FramesContainer.encoder.encode(body) else {
            callbackQueue.async { completion(.refused(status: 0, code: "encode")) }
            return
        }
        send(path, method: "POST", bearer: bearer, body: data, headers: ["Content-Type": "application/json"], completion: completion)
    }

    func put(_ path: String, bearer: String, body: Data, headers: [String: String], completion: @escaping (BehaviorAnswer) -> Void) {
        send(path, method: "PUT", bearer: bearer, body: body, headers: headers, completion: completion)
    }

    private func send(_ path: String, method: String, bearer: String, body: Data, headers: [String: String], completion: @escaping (BehaviorAnswer) -> Void) {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(sdkHeader, forHTTPHeaderField: "X-Reos-Sdk")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body
        let queue = callbackQueue
        let task = session.dataTask(with: request) { data, response, error in
            let answer = Self.classify(data: data, response: response, error: error)
            queue.async { completion(answer) }
        }
        task.resume()
    }

    static func classify(data: Data?, response: URLResponse?, error: Error?) -> BehaviorAnswer {
        guard error == nil, let http = response as? HTTPURLResponse else { return .failed }
        let body = data ?? Data()
        let object: [String: JSONValue]? = body.isEmpty || body.count > APIClient.maxResponseBytes
            ? nil
            : (try? JSONDecoder().decode(JSONValue.self, from: body)).flatMap { value in
                if case let .object(dict) = value { return dict }
                return nil
            }
        switch http.statusCode {
        case 200 ... 299:
            if let object, object["disabled"] == .bool(true) { return .disabled }
            if http.statusCode == 200, !body.isEmpty, object == nil { return .failed }
            return .ok(object ?? [:])
        case 401:
            let code = errorCode(object)
            return code == "invalid_token" || code == "token_expired" ? .tokenRefused : .refused(status: 401, code: code)
        case 429:
            let raw = http.value(forHTTPHeaderField: "Retry-After").flatMap { TimeInterval($0.trimmingCharacters(in: .whitespaces)) }
            return .rateLimited(min(max(raw ?? 60, 1), 3600))
        case 400 ... 499:
            return .refused(status: http.statusCode, code: errorCode(object))
        default:
            return .failed
        }
    }

    /// `X-Reos-Screen` of a backdrop. A header carries only ASCII:
    /// a key beyond it (or with a `%`) goes percent-encoded as UTF-8, as
    /// `encodeURIComponent` does, marked `X-Reos-Screen-Encoding: uri`.
    static func screenHeaders(_ screenKey: String) -> [String: String] {
        if screenKey.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7E && $0 != "%" }) {
            return ["X-Reos-Screen": screenKey]
        }
        var out = ""
        out.reserveCapacity(screenKey.utf8.count * 3)
        for byte in screenKey.utf8 {
            if unreservedBytes.contains(byte) {
                out.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                out += "%" + String(hexDigits[Int(byte >> 4)]) + String(hexDigits[Int(byte & 0xF)])
            }
        }
        return ["X-Reos-Screen": out, "X-Reos-Screen-Encoding": "uri"]
    }

    /// What `encodeURIComponent` leaves as it is.
    private static let unreservedBytes: Set<UInt8> = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()".utf8
    )

    private static let hexDigits = Array("0123456789ABCDEF")

    private static func errorCode(_ object: [String: JSONValue]?) -> String? {
        guard case let .object(error)? = object?["error"], case let .string(code)? = error["code"] else { return nil }
        return code
    }
}

// MARK: - Request and answer shapes

/// `BehaviorClipStartRequest` (native: no `auth`, the bearer carries it).
struct ClipStartRequest: Encodable, Equatable {
    struct Trigger: Encodable, Equatable {
        let type: String
        let at: String
        let signal: String?
    }

    let ticket: String
    let ruleId: String
    let trigger: Trigger
    let pageKey: String
}

/// A granted clip.
struct ClipGrant: Equatable {
    let clipId: String
    let uploadToken: String
    let maxChunks: Int
    let maxChunkBytes: Int
    let afterSeconds: Int

    static func parse(_ object: [String: JSONValue]) -> ClipGrant? {
        guard case let .string(clipId)? = object["clipId"], !clipId.isEmpty,
              case let .string(token)? = object["uploadToken"], !token.isEmpty
        else { return nil }
        func int(_ key: String) -> Int? {
            switch object[key] {
            case let .int(v)?: return v
            case let .double(v)? where v.isFinite: return Int(v)
            default: return nil
            }
        }
        return ClipGrant(
            clipId: clipId,
            uploadToken: token,
            maxChunks: min(max(int("maxChunks") ?? FramesContainer.maxChunks, 1), FramesContainer.maxChunks),
            maxChunkBytes: min(max(int("maxChunkBytes") ?? FramesContainer.maxChunkBytes, 16384), FramesContainer.maxChunkBytes),
            afterSeconds: min(max(int("afterSeconds") ?? 0, 0), 600)
        )
    }
}

/// `BehaviorClipFinishRequest` (native: the upload token is the bearer).
struct ClipFinishRequest: Encodable, Equatable {
    let chunks: Int
    let durationMs: Int64
    let endedBy: String
}

/// `HeatmapPageView` of a screen.
struct HeatmapView: Encodable, Equatable {
    /// Whole points.
    struct Viewport: Encodable, Equatable {
        let w: Int
        let h: Int
    }

    struct Click: Encodable, Equatable {
        let sel: String
        let ox: Double
        let oy: Double
        let x: Double
        let y: Double
        let t: Int64
        var rage: Bool?
        var dead: Bool?
        var error: Bool?
    }

    let heatmapId: String
    let pageKey: String
    let device: String
    let viewport: Viewport
    let docHeight: Double
    let maxScrollPct: Int
    let dwellMs: Int64
    let startedAt: String
    let clicks: [Click]
    let droppedClicks: Int
    let segment: [String: ReosValue]
    let newVisitor: Bool
}

struct HeatmapBatch: Encodable, Equatable {
    let batchId: String
    let views: [HeatmapView]
}
