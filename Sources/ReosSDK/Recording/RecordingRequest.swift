import Foundation

/// `startAppRecording`'s params (`StartRecordingParams`),
/// checked. The upload target must be the uploader route on the
/// environment origin: recordings go to Reos and nowhere else.
struct RecordingRequest: Equatable {
    let sessionId: String
    let joinToken: String
    let uploaderURL: URL
    let microphone: Bool
    let camera: Bool
    /// Clamped to 1...3600.
    let maxSeconds: Int
    let resumeAfterBackground: Bool
    let collapse: Bool
    let stopLabel: String
    let recordingLabel: String

    static func parse(_ params: [String: Any], origin: EnvironmentOrigin) -> Result<RecordingRequest, BridgeError> {
        func invalid(_ message: String) -> Result<RecordingRequest, BridgeError> {
            .failure(BridgeError(.invalidParams, message))
        }
        guard let target = params.object("target") else { return invalid("target is required.") }
        guard let sessionId = target.string("sessionId"), isSessionId(sessionId) else {
            return invalid("target.sessionId is not a session id.")
        }
        guard let joinToken = target.string("joinToken"), !joinToken.isEmpty, joinToken.count <= 1024,
              joinToken.allSatisfy({ $0.isASCII && !$0.isWhitespace && !$0.isNewline })
        else { return invalid("target.joinToken is required.") }
        // The join token goes there: the uploader route on the environment
        // origin only (a `/us` prefix allowed, the query free).
        let path = "/api/recordings/\(sessionId)/uploader"
        guard let raw = target.string("uploaderUrl"), let url = URL(string: raw),
              origin.contains(url), [path, "/us" + path].contains(url.path),
              url.user == nil, url.password == nil, url.fragment == nil
        else { return invalid("target.uploaderUrl must be this session's uploader on the Reos origin.") }
        guard let microphone = params.bool("microphone"), let camera = params.bool("camera"),
              let resume = params.bool("resumeAfterBackground"), let collapse = params.bool("collapse")
        else { return invalid("microphone, camera, resumeAfterBackground and collapse are required booleans.") }
        guard let seconds = params.number("maxSeconds") else { return invalid("maxSeconds is required.") }
        guard let labels = params.object("labels"),
              let stop = labels.string("stop")?.trimmingCharacters(in: .whitespacesAndNewlines), !stop.isEmpty,
              let recording = labels.string("recording")?.trimmingCharacters(in: .whitespacesAndNewlines), !recording.isEmpty
        else { return invalid("labels.stop and labels.recording are required.") }
        let clamped = Int(min(max(seconds.rounded(.down), Double(RecordingConfig.minSeconds)), Double(RecordingConfig.maxSeconds)))
        return .success(RecordingRequest(
            sessionId: sessionId,
            joinToken: joinToken,
            uploaderURL: url,
            microphone: microphone,
            camera: camera,
            maxSeconds: clamped,
            resumeAfterBackground: resume,
            collapse: collapse,
            stopLabel: String(stop.prefix(80)),
            recordingLabel: String(recording.prefix(80))
        ))
    }

    /// A uuid or similar opaque id: letters, digits, `-`, `_`, at most 128.
    static func isSessionId(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 128 && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}
