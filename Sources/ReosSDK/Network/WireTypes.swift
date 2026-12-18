import Foundation

// The REST API's wire shapes, field for field. Optionals encode as
// absent keys, never null. Responses decode leniently: an unknown or
// malformed optional field reads as absent instead of failing the response.

typealias Props = [String: ReosValue]

enum Presentation: String, Codable, CaseIterable {
    case sheet, fullscreen, overlay
}

/// `PresentationStyle`: a presentation plus `hidden`.
enum PresentationStyle: String, CaseIterable {
    case sheet, fullscreen, overlay, hidden
}

enum InitReason: String, Encodable {
    case launch, foreground, refresh
}

struct InitRequest: Encodable, Equatable {
    struct App: Encodable, Equatable { let id: String; let version: String; let build: String }
    struct Device: Encodable, Equatable { let model: String; let osVersion: String; let type: String }
    struct Wrapper: Encodable, Equatable { let name: String; let version: String }

    let deviceId: String
    let reason: InitReason
    let platform: String
    let sdkVersion: String
    let bridgeVersion: Int
    let wrapper: Wrapper?
    let capabilities: [String]
    let app: App
    let device: Device
    let locale: String
    let timezone: String
    let user: UserPayload?
}

struct UserPayload: Codable, Equatable {
    let userId: String
    let userHash: String?
    let traits: Props?
}

struct PresentInstruction: Decodable, Equatable {
    let id: String
    let url: String
    let presentation: String
    let delayMs: Int
    let expiresAt: String

    private enum CodingKeys: String, CodingKey { case id, url, presentation, delayMs, expiresAt }

    init(id: String, url: String, presentation: String, delayMs: Int, expiresAt: String) {
        self.id = id
        self.url = url
        self.presentation = presentation
        self.delayMs = delayMs
        self.expiresAt = expiresAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        url = try c.decode(String.self, forKey: .url)
        presentation = try c.decode(String.self, forKey: .presentation)
        delayMs = (try? c.decodeIfPresent(Int.self, forKey: .delayMs)) ?? 0
        expiresAt = try c.decode(String.self, forKey: .expiresAt)
    }
}

struct FeedbackConfig: Decodable, Equatable {
    let enabled: Bool
    let url: String
    let presentation: String
    let shake: Bool
    let minBridge: Int
}

struct VerifiedUser: Decodable, Equatable {
    let verified: Bool
}

enum InitResponse: Equatable {
    case disabled(recheckAfterSeconds: Double)
    case enabled(EnabledInit)
}

struct EnabledInit: Equatable {
    let token: String
    let tokenExpiresAt: Date
    let refreshAfterSeconds: Double
    let user: VerifiedUser?
    let warnings: [String]
    let feedback: FeedbackConfig?
    let trackEvents: [String]
    let present: PresentInstruction?
    /// Behavior capture; nil
    /// when absent or of a version this SDK does not know.
    var capture: CaptureSection? = nil
    /// How to draw around a page that has not said so itself; nil from an
    /// older server.
    var frames: NativeFrames? = nil
}

extension InitResponse {
    /// What the server sends today; also the cooldown after a 403
    /// `disabled`, which carries none.
    static let defaultRecheckSeconds: Double = 21600
}

extension InitResponse: Decodable {
    private enum CodingKeys: String, CodingKey {
        case enabled, recheckAfterSeconds, token, tokenExpiresAt, refreshAfterSeconds, user, warnings, feedback, trackEvents, present, capture, frame
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let enabled = try c.decode(Bool.self, forKey: .enabled)
        guard enabled else {
            let recheck = (try? c.decodeIfPresent(Double.self, forKey: .recheckAfterSeconds))
            self = .disabled(recheckAfterSeconds: recheck ?? Self.defaultRecheckSeconds)
            return
        }
        let token = try c.decode(String.self, forKey: .token)
        let expiresRaw = try c.decode(String.self, forKey: .tokenExpiresAt)
        guard let expires = WireDate.parse(expiresRaw) else {
            throw DecodingError.dataCorruptedError(forKey: .tokenExpiresAt, in: c, debugDescription: "not an ISO-8601 date")
        }
        let refresh = (try? c.decodeIfPresent(Double.self, forKey: .refreshAfterSeconds))
        self = .enabled(EnabledInit(
            token: token,
            tokenExpiresAt: expires,
            refreshAfterSeconds: refresh ?? 3600,
            user: (try? c.decodeIfPresent(VerifiedUser.self, forKey: .user)),
            warnings: (try? c.decodeIfPresent([String].self, forKey: .warnings)) ?? [],
            feedback: (try? c.decodeIfPresent(FeedbackConfig.self, forKey: .feedback)),
            trackEvents: (try? c.decodeIfPresent([String].self, forKey: .trackEvents)) ?? [],
            present: (try? c.decodeIfPresent(PresentInstruction.self, forKey: .present)),
            capture: CaptureSection.parse((try? c.decodeIfPresent(JSONValue.self, forKey: .capture))?.foundation),
            frames: NativeFrames.parse((try? c.decodeIfPresent(JSONValue.self, forKey: .frame))?.foundation)
        ))
    }
}

struct IdentifyRequest: Encodable, Equatable {
    let userId: String
    let userHash: String?
    let traits: Props?
}

struct IdentifyResponse: Decodable, Equatable {
    let token: String
    let tokenExpiresAt: Date
    let user: VerifiedUser?
    let warnings: [String]

    private enum CodingKeys: String, CodingKey { case token, tokenExpiresAt, user, warnings }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        token = try c.decode(String.self, forKey: .token)
        let raw = try c.decode(String.self, forKey: .tokenExpiresAt)
        guard let date = WireDate.parse(raw) else {
            throw DecodingError.dataCorruptedError(forKey: .tokenExpiresAt, in: c, debugDescription: "not an ISO-8601 date")
        }
        tokenExpiresAt = date
        user = (try? c.decodeIfPresent(VerifiedUser.self, forKey: .user))
        warnings = (try? c.decodeIfPresent([String].self, forKey: .warnings)) ?? []
    }
}

struct TrackEvent: Encodable, Equatable {
    let id: String
    let name: String
    let properties: Props?
    let timestamp: String
}

struct TrackRequest: Encodable, Equatable {
    let events: [TrackEvent]
}

struct TrackResponse: Decodable, Equatable {
    let accepted: Int
    let present: PresentInstruction?
    let trackEvents: [String]?

    private enum CodingKeys: String, CodingKey { case accepted, present, trackEvents }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accepted = (try? c.decodeIfPresent(Int.self, forKey: .accepted)) ?? 0
        present = (try? c.decodeIfPresent(PresentInstruction.self, forKey: .present))
        trackEvents = (try? c.decodeIfPresent([String].self, forKey: .trackEvents))
    }
}

enum AckStatus: String, Encodable {
    case shown, dropped, closed
}

enum AckReason: String, Encodable {
    // dropped
    case busy, background, expired, hostVetoed = "host_vetoed", unsupported, loadFailed = "load_failed"
    // closed
    case page, userSwipe = "user_swipe", back, host, error
}

struct PresentAckRequest: Encodable, Equatable {
    let id: String
    let status: AckStatus
    let reason: AckReason?
    let durationMs: Int?
}

/// Any 200 body: the ack's `{ok: true}` is not worth a type.
struct IgnoredResponse: Decodable {}

/// ISO-8601 UTC with milliseconds on the wire; parsing also takes no fraction.
enum WireDate {
    private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let lock = NSLock()

    static func format(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return withFraction.string(from: date)
    }

    static func parse(_ string: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return withFraction.date(from: string) ?? plain.date(from: string)
    }
}
