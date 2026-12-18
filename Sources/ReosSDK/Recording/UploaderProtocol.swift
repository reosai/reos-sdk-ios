import Foundation

// The wire side of `POST <uploaderUrl>` (`/api/recordings/:sessionId/uploader`,
// the recording uploader). Same ops and error reading as the Reos recorder
// app's uploader, without its App Group journal or participant copy.
//
// Two rules this file exists to keep:
//  - `abort` is not an op here at all. It deletes every landed part; the SDK
//    never sends it (a test greps the package for it).
//  - The part ETag comes from the PUT's `ETag` response header, quoted, and
//    `record_part` takes it verbatim.

/// `reason` of `complete` / `close_segment`, `RecordingCompleteReason` on the
/// server.
enum CompleteReason: String {
    /// The user stopped it (the pill, the page, or the page closing).
    case userStop = "user_stop"
    /// The system ended the capture (ReplayKit stopped, heat, storage).
    case shareStopped = "share_stopped"
    /// The app went to the background with capture running.
    case pageLeft = "page_left"
}

enum UploaderOp {
    /// `segmentIndex` nil: the single upload. Set: opens that segment of a
    /// segmented recording.
    case initiate(segmentIndex: Int?, webcamCaptured: Bool)
    case signPart(partNumber: Int)
    case recordPart(partNumber: Int, etag: String)
    /// A tail checkpoint: the unsent bytes, uploaded to `slot`, stand
    /// for the start of part `tailOf`.
    case recordTail(slot: Int, etag: String, tailOf: Int)
    case heartbeat
    case complete(durationMs: Int, reason: CompleteReason)
    case closeSegment(durationMs: Int, reason: CompleteReason)
    case status
    /// Safe teardown: bumps the heartbeat and lets the watchdog finalize from
    /// the landed parts.
    case clientLeaving

    var name: String {
        switch self {
        case .initiate: return "initiate"
        case .signPart: return "sign_part"
        case .recordPart, .recordTail: return "record_part"
        case .heartbeat: return "heartbeat"
        case .complete: return "complete"
        case .closeSegment: return "close_segment"
        case .status: return "status"
        case .clientLeaving: return "client_leaving"
        }
    }

    /// The JSON body, minus `clientInstanceId`, which the transport adds to
    /// every op (one id per recording, on every op).
    func body(startedAtMs: Int64) -> [String: Any] {
        switch self {
        case let .initiate(segmentIndex, webcamCaptured):
            var body: [String: Any] = [
                "op": name,
                "mimeType": RecordingConfig.mimeType,
                "startedAtMs": startedAtMs,
                // Every op of this client carries the id, so the fence may
                // refuse one that does not.
                "strictFence": true,
                // What the file really holds: the camera bubble is in the
                // frames only when it ran (the study's `recordWebcam` is the
                // author's intent, not this).
                "webcamCaptured": webcamCaptured,
            ]
            if let segmentIndex { body["segmentIndex"] = segmentIndex }
            return body
        case let .signPart(partNumber):
            return ["op": name, "partNumber": partNumber]
        case let .recordPart(partNumber, etag):
            return ["op": name, "partNumber": partNumber, "etag": etag]
        case let .recordTail(slot, etag, tailOf):
            return ["op": name, "partNumber": slot, "etag": etag, "tail": true, "tailOf": tailOf]
        case .heartbeat, .status, .clientLeaving:
            return ["op": name]
        case let .complete(durationMs, reason), let .closeSegment(durationMs, reason):
            return ["op": name, "durationMs": durationMs, "reason": reason.rawValue]
        }
    }
}

/// The union of every op's reply, every field optional: a 202 with no body
/// (a `complete` racing the server's own finalize) decodes as empty.
struct UploaderResult: Decodable, Equatable {
    var ok: Bool?
    var status: ServerSessionStatus?
    var uploadId: String?
    var partSize: Int?
    var nextPartNumber: Int?
    var url: URL?
    var segmentIndex: Int?
    var nextSegmentIndex: Int?
    var segmented: Bool?
    var finalized: Bool?
    /// `initiate`: the server keeps tail checkpoints.
    var tailCheckpoints: Bool?

    private enum CodingKeys: String, CodingKey {
        case ok, status, uploadId, partSize, nextPartNumber, url, segmentIndex, nextSegmentIndex, segmented, finalized, tailCheckpoints
    }

    init() {}

    /// Lenient: a status this build does not know reads as nil instead of
    /// failing the whole reply.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try? container.decodeIfPresent(Bool.self, forKey: .ok)
        status = try? container.decodeIfPresent(ServerSessionStatus.self, forKey: .status)
        uploadId = try? container.decodeIfPresent(String.self, forKey: .uploadId)
        partSize = try? container.decodeIfPresent(Int.self, forKey: .partSize)
        nextPartNumber = try? container.decodeIfPresent(Int.self, forKey: .nextPartNumber)
        url = try? container.decodeIfPresent(URL.self, forKey: .url)
        segmentIndex = try? container.decodeIfPresent(Int.self, forKey: .segmentIndex)
        nextSegmentIndex = try? container.decodeIfPresent(Int.self, forKey: .nextSegmentIndex)
        segmented = try? container.decodeIfPresent(Bool.self, forKey: .segmented)
        finalized = try? container.decodeIfPresent(Bool.self, forKey: .finalized)
        tailCheckpoints = try? container.decodeIfPresent(Bool.self, forKey: .tailCheckpoints)
    }
}

/// The session lifecycle the recorder reports back.
enum ServerSessionStatus: String, Decodable, Equatable {
    case scheduled
    case recording
    case paused
    case betweenSegments = "between_segments"
    case finalizing
    case processing
    case completed
    case failed

    /// The server moved past `recording`: stop sending.
    var isFinalized: Bool {
        switch self {
        case .processing, .completed, .failed: return true
        case .scheduled, .recording, .paused, .betweenSegments, .finalizing: return false
        }
    }

    /// Whether the recording is actually kept. `failed` is finalized and lost.
    var isRecordingSafe: Bool {
        self == .processing || self == .completed
    }
}

enum UploaderError: Error, Equatable {
    /// No usable network. Retryable.
    case transport(String)
    case http(status: Int, code: String?, serverStatus: ServerSessionStatus?, nextSegmentIndex: Int? = nil)
    /// A 2xx without what the op needs (a `sign_part` with no url).
    case badResponse(String)

    /// The server already finalized this session: terminal.
    var finalizedStatus: ServerSessionStatus? {
        guard case let .http(status, _, serverStatus, _) = self else { return nil }
        if let serverStatus, serverStatus.isFinalized { return serverStatus }
        if status == 410 { return .completed }
        return nil
    }

    var code: String? {
        guard case let .http(_, code, _, _) = self else { return nil }
        return code
    }

    var httpStatus: Int? {
        guard case let .http(status, _, _, _) = self else { return nil }
        return status
    }

    var isSegmentMismatch: Bool { httpStatus == 409 && code == "segment_mismatch" }
    var isStaleWriter: Bool { httpStatus == 409 && code == "stale_writer" }

    /// Worth another attempt. A 403 is retried a few times only (counted by
    /// the caller): an expired credential does not recover by asking again.
    var isRetryable: Bool {
        if finalizedStatus != nil { return false }
        switch self {
        case .transport, .badResponse:
            return true
        case let .http(status, code, _, _):
            if code == "processing_restricted" || code == "owned_by_other_client" { return false }
            if status == 409 { return false }
            return status == 403 || status == 429 || status == 503 || status >= 500
        }
    }
}

/// The two network shapes the uploader needs, behind a protocol so the op
/// sequence and its retries are testable without a server.
protocol UploaderTransport: AnyObject {
    func perform(_ op: UploaderOp) async throws -> UploaderResult
    /// PUTs one part from a file to its presigned url; returns the ETag header.
    func putPart(fileURL: URL, to url: URL) async throws -> String
}

/// `UploaderTransport` over `URLSession`, authenticated by the join token.
final class HTTPUploaderTransport: UploaderTransport {
    private let uploaderURL: URL
    private let joinToken: String
    private let clientInstanceId: String
    private let startedAtMs: Int64
    private let session: URLSession
    private let sdkHeader: String

    /// `sdkHeader`: `X-Reos-Sdk`, the wrapper included (`ReosOptions.wrapper`).
    /// No default, so a caller cannot drop the wrapper by leaving it out.
    init(uploaderURL: URL, joinToken: String, clientInstanceId: String, startedAtMs: Int64, session: URLSession,
         sdkHeader: String) {
        self.uploaderURL = uploaderURL
        self.sdkHeader = sdkHeader
        self.joinToken = joinToken
        self.clientInstanceId = clientInstanceId
        self.startedAtMs = startedAtMs
        self.session = session
    }

    /// No cookies (the uploader's auth is the header), a request timeout that
    /// kills a stalled transfer, and a resource timeout well under the
    /// server's 300 s heartbeat grace.
    static func makeSession(protocolClasses: [AnyClass]? = nil) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = RecordingConfig.uploadResourceTimeout
        configuration.networkServiceType = .responsiveData
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        return URLSession(configuration: configuration)
    }

    func perform(_ op: UploaderOp) async throws -> UploaderResult {
        var request = URLRequest(url: uploaderURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(joinToken, forHTTPHeaderField: "x-usability-join-token")
        request.setValue(sdkHeader, forHTTPHeaderField: "X-Reos-Sdk")
        var body = op.body(startedAtMs: startedAtMs)
        body["clientInstanceId"] = clientInstanceId
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await load(request)
        guard (200 ..< 300).contains(response.statusCode) else {
            let envelope = try? JSONDecoder().decode(UploaderErrorBody.self, from: data)
            throw UploaderError.http(
                status: response.statusCode,
                code: envelope?.code ?? envelope?.error,
                serverStatus: envelope?.status,
                nextSegmentIndex: envelope?.nextSegmentIndex
            )
        }
        return (try? JSONDecoder().decode(UploaderResult.self, from: data)) ?? UploaderResult()
    }

    func putPart(fileURL: URL, to url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        // No auth header: the url is presigned, and a header would change the
        // signed request.
        let response: HTTPURLResponse = try await withCheckedThrowingContinuation { continuation in
            session.uploadTask(with: request, fromFile: fileURL) { _, response, error in
                if let error { return continuation.resume(throwing: UploaderError.transport(error.localizedDescription)) }
                guard let http = response as? HTTPURLResponse else {
                    return continuation.resume(throwing: UploaderError.badResponse("not an HTTP response"))
                }
                continuation.resume(returning: http)
            }.resume()
        }
        guard (200 ..< 300).contains(response.statusCode) else {
            throw UploaderError.http(status: response.statusCode, code: nil, serverStatus: nil)
        }
        guard let etag = response.value(forHTTPHeaderField: "ETag"), !etag.isEmpty else {
            throw UploaderError.badResponse("the part PUT carried no ETag header")
        }
        return etag
    }

    /// `URLSession.data(for:)` is iOS 15; the completion form keeps one shape
    /// for both calls.
    private func load(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            session.dataTask(with: request) { data, response, error in
                if let error { return continuation.resume(throwing: UploaderError.transport(error.localizedDescription)) }
                guard let http = response as? HTTPURLResponse else {
                    return continuation.resume(throwing: UploaderError.badResponse("not an HTTP response"))
                }
                continuation.resume(returning: (data ?? Data(), http))
            }.resume()
        }
    }
}

/// The uploader's error envelope; every field optional so a plain or empty
/// body falls back to the status alone.
private struct UploaderErrorBody: Decodable {
    let error: String?
    let code: String?
    let status: ServerSessionStatus?
    let nextSegmentIndex: Int?

    private enum CodingKeys: String, CodingKey { case error, code, status, nextSegmentIndex }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        error = try? container.decodeIfPresent(String.self, forKey: .error)
        code = try? container.decodeIfPresent(String.self, forKey: .code)
        status = try? container.decodeIfPresent(ServerSessionStatus.self, forKey: .status)
        nextSegmentIndex = try? container.decodeIfPresent(Int.self, forKey: .nextSegmentIndex)
    }
}

/// Tail checkpoint slots, the same as the server's: part numbers
/// no part reaches, a fresh one each time, so a late PUT replaces nothing.
enum TailSlots {
    static let first = 5001
    static let last = 10000

    static func next(_ slot: Int) -> Int { slot >= last ? first : slot + 1 }

    /// Random, so a new writer does not walk the slots an earlier one's PUT
    /// may still land in.
    static func start() -> Int { Int.random(in: first ... last) }
}

/// Exponential backoff with full jitter (1 s base, 30 s cap), as the web
/// client does.
enum RetryBackoff {
    static func delay(attempt: Int, random: () -> Double = { Double.random(in: 0 ... 1) }) -> TimeInterval {
        guard attempt > 0 else { return 0 }
        let exponential = pow(2, Double(min(attempt - 1, 16)))
        return random() * min(exponential, 30)
    }
}
