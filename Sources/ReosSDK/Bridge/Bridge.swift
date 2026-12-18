import WebKit

/// `BridgeErrorCode`.
enum BridgeErrorCode: String {
    case unknownMethod = "unknown_method"
    case invalidParams = "invalid_params"
    case forbidden
    case unavailable
    case permissionDenied = "permission_denied"
    case busy
    case noScreenshot = "no_screenshot"
    case cancelled
    case notReady = "not_ready"
    case `internal`
}

struct BridgeError: Error, Equatable {
    let code: BridgeErrorCode
    let message: String

    init(_ code: BridgeErrorCode, _ message: String) {
        self.code = code
        self.message = message
    }
}

typealias BridgeReply = (Result<[String: Any], BridgeError>) -> Void

/// One web-to-native method. `params` is the request's `params` object
/// (empty when absent). `reply` must be called exactly once; the bridge
/// guards against a second call.
struct BridgeMethod {
    let run: (_ params: [String: Any], _ reply: @escaping BridgeReply) -> Void

    init(_ run: @escaping (_ params: [String: Any], _ reply: @escaping BridgeReply) -> Void) {
        self.run = run
    }
}

/// The iOS transport of bridge protocol v1:
/// `WKScriptMessageHandlerWithReply` named `reos` in the page content world.
///
/// Every message is checked for frame and origin first: only the main frame
/// on the environment origin reaches a method, anything else gets
/// `forbidden`. Until `hello` succeeds on the current document every other
/// method answers `not_ready`, and events are buffered (last 20) and flushed
/// after the `hello` reply.
///
/// Methods are registered by name, so a capability module (app recording)
/// adds its methods without touching this class. Main thread only.
final class Bridge: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = "reos"
    static let maxBufferedEvents = 20

    let origin: EnvironmentOrigin
    weak var webView: WKWebView?

    private var methods: [String: BridgeMethod] = [:]
    private(set) var helloDone = false
    private var bufferedEvents: [[String: Any]] = []
    /// Bumped on every new document, so a reply that lands after a full
    /// navigation does not mark the new document ready.
    private var documentGeneration = 0

    init(origin: EnvironmentOrigin) {
        self.origin = origin
    }

    func register(_ name: String, _ method: BridgeMethod) {
        methods[name] = method
    }

    /// A new document committed: it has to say `hello` again.
    func documentDidChange() {
        documentGeneration += 1
        helloDone = false
    }

    /// Sends an event, or buffers it until `hello`.
    func send(event: String, data: [String: Any]) {
        let envelope: [String: Any] = ["v": 1, "event": event, "data": data]
        guard helloDone else {
            bufferedEvents.append(envelope)
            if bufferedEvents.count > Self.maxBufferedEvents { bufferedEvents.removeFirst() }
            return
        }
        deliver(envelope)
    }

    private func deliver(_ envelope: [String: Any]) {
        guard let webView, origin.contains(webView.url) else { return }
        webView.callAsyncJavaScript(
            "window.ReosNative && window.ReosNative._receive(e)",
            arguments: ["e": envelope],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    private func flushBufferedEvents() {
        let events = bufferedEvents
        bufferedEvents.removeAll()
        events.forEach(deliver)
    }

    // MARK: - WKScriptMessageHandlerWithReply

    func userContentController(
        _: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        let frame = message.frameInfo
        let securityOrigin = frame.securityOrigin
        let allowed = frame.isMainFrame
            && origin.matches(scheme: securityOrigin.protocol, host: securityOrigin.host, port: securityOrigin.port)
        handle(body: message.body, allowedFrame: allowed, replyHandler: replyHandler)
    }

    /// The message path without WebKit types, for tests.
    func handle(body: Any, allowedFrame: Bool, replyHandler: @escaping (Any?, String?) -> Void) {
        let request = body as? [String: Any]
        let id = Self.requestId(request)

        var replied = false
        let reply: (Result<[String: Any], BridgeError>) -> Void = { result in
            guard !replied else { return }
            replied = true
            replyHandler(Self.envelope(id: id, result: result), nil)
        }

        guard allowedFrame else {
            Log.debug("bridge: refused a message from another frame or origin")
            reply(.failure(BridgeError(.forbidden, "Only the main frame on the Reos origin may use the bridge.")))
            return
        }
        guard let request, Self.isVersion1(request["v"]), id != nil, let method = request["method"] as? String else {
            reply(.failure(BridgeError(.invalidParams, "Not a bridge v1 request.")))
            return
        }
        let params: [String: Any]
        switch request["params"] {
        case nil, is NSNull: params = [:]
        case let object as [String: Any]: params = object
        default:
            reply(.failure(BridgeError(.invalidParams, "params must be an object.")))
            return
        }
        guard let handler = methods[method] else {
            reply(.failure(BridgeError(.unknownMethod, "Unknown method \(method).")))
            return
        }
        if method == "hello" {
            let generation = documentGeneration
            handler.run(params) { [weak self] result in
                reply(result)
                guard let self, case .success = result, generation == self.documentGeneration else { return }
                self.helloDone = true
                self.flushBufferedEvents()
            }
            return
        }
        guard helloDone else {
            reply(.failure(BridgeError(.notReady, "Call hello first.")))
            return
        }
        handler.run(params, reply)
    }

    private static func requestId(_ request: [String: Any]?) -> String? {
        guard let id = request?["id"] as? String, !id.isEmpty, id.count <= 64 else { return nil }
        return id
    }

    private static func isVersion1(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return number.intValue == 1 && number.doubleValue == 1
    }

    static func envelope(id: String?, result: Result<[String: Any], BridgeError>) -> [String: Any] {
        switch result {
        case let .success(value):
            return ["v": 1, "id": id ?? "", "ok": true, "result": value]
        case let .failure(error):
            return ["v": 1, "id": id ?? "", "ok": false, "error": ["code": error.code.rawValue, "message": error.message]]
        }
    }
}

/// Encodable to the property-list shapes WebKit passes to JavaScript.
enum BridgeJSON {
    static func object<T: Encodable>(_ value: T) -> [String: Any] {
        guard let data = try? APIClient.encoder.encode(value),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return object
    }
}

/// Typed reads of a bridge `params` object.
extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String? { self[key] as? String }

    func bool(_ key: String) -> Bool? {
        guard let number = self[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    func number(_ key: String) -> Double? {
        guard let number = self[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        return value.isFinite ? value : nil
    }

    func object(_ key: String) -> [String: Any]? { self[key] as? [String: Any] }
}
