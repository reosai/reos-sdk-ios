import Foundation

// `init.capture` of an app channel, field for field with the server's
// contract. Decoded leniently: an unknown trigger, a malformed rule or
// heatmap drops that entry, never the section; a `config.v` this SDK does
// not know, or a `replay` without `frames`, records nothing.

/// `SdkCaptureSection`.
struct CaptureSection: Equatable {
    let waitForConsent: Bool
    let config: CaptureConfig
}

struct CaptureConfig: Equatable {
    let replay: ReplayConfig?
    let heatmap: HeatmapConfig?
}

struct ReplayConfig: Equatable {
    let ticket: String
    let rules: [ReplayRule]
    let masking: MaskingConfig
    let bufferSeconds: Int
    let frames: FrameSettings
}

struct ReplayRule: Equatable {
    enum Kind: String { case record, attach }

    let id: String
    let kind: Kind
    let trigger: ReplayTrigger
    let beforeSeconds: Int
    let afterSeconds: Int
}

enum ReplayTrigger: Equatable {
    case pageView(UrlRule)
    case event(String)
    case signal(BehaviorSignal, UrlRule?)
    /// Attach triggers. The in-app bridge does not report the
    /// response or feedback id they link to yet, so they never fire here.
    case surveyAnswered
    case feedbackSubmitted

    var wireType: String {
        switch self {
        case .pageView: return "page_view"
        case .event: return "event"
        case .signal: return "signal"
        case .surveyAnswered: return "survey_answered"
        case .feedbackSubmitted: return "feedback_submitted"
        }
    }
}

enum BehaviorSignal: String, Equatable {
    case rageClick = "rage_click"
    case deadClick = "dead_click"
    case errorClick = "error_click"
}

enum MaskingPreset: String, Equatable {
    case basic, moderate, strict
}

/// `BehaviorMasking`. On an app channel the selectors are view identifiers
/// (`accessibilityIdentifier`), matched exactly.
struct MaskingConfig: Equatable {
    let preset: MaskingPreset
    let maskIdentifiers: Set<String>
    let blockIdentifiers: Set<String>

    static let `default` = MaskingConfig(preset: .moderate, maskIdentifiers: [], blockIdentifiers: [])

    /// Identifiers whose views are painted out.
    var hiddenIdentifiers: Set<String> { maskIdentifiers.union(blockIdentifiers) }
}

/// `NativeFrameSettings`, clamped to the contract's limits.
struct FrameSettings: Equatable {
    var shortSide: Int = 360
    var quality: Double = 0.6
    var idleFps: Double = 1
    var activeFps: Double = 2
    var chunkSeconds: Double = 5
    var bufferBytes: Int = 8 * 1024 * 1024
}

struct HeatmapConfig: Equatable {
    struct Heatmap: Equatable {
        let id: String
        let url: UrlRule
        let sample: Double
    }

    struct Snapshot: Equatable {
        let heatmapId: String
        let device: String
        let ticket: String
        let masking: MaskingConfig
    }

    let heatmaps: [Heatmap]
    let segmentTraits: [String]
    let newVisitor: Bool
    let snapshot: Snapshot?
}

// MARK: - Decoding

extension CaptureSection {
    /// The section of an `init` answer, or nil when absent, not enabled, or
    /// of a version this SDK does not know.
    static func parse(_ raw: Any?) -> CaptureSection? {
        guard let object = raw as? [String: Any],
              object["v"] as? Int == 1,
              object["enabled"] as? Bool == true,
              let config = object["config"] as? [String: Any],
              config["v"] as? Int == 1
        else { return nil }
        let parsed = CaptureConfig(
            replay: ReplayConfig.parse(config["replay"]),
            heatmap: HeatmapConfig.parse(config["heatmap"])
        )
        guard parsed.replay != nil || parsed.heatmap != nil else { return nil }
        return CaptureSection(waitForConsent: object["waitForConsent"] as? Bool ?? false, config: parsed)
    }
}

extension ReplayConfig {
    static func parse(_ raw: Any?) -> ReplayConfig? {
        guard let object = raw as? [String: Any],
              let ticket = object["ticket"] as? String, !ticket.isEmpty,
              let frames = FrameSettings.parse(object["frames"])
        else { return nil }
        let rules = (object["rules"] as? [Any] ?? []).compactMap(ReplayRule.parse)
        guard !rules.isEmpty else { return nil }
        let buffer = min(max(intValue(object["bufferSeconds"]) ?? 0, 0), 120)
        return ReplayConfig(
            ticket: ticket,
            rules: rules,
            masking: MaskingConfig.parse(object["masking"]),
            bufferSeconds: buffer,
            frames: frames
        )
    }
}

extension ReplayRule {
    static func parse(_ raw: Any) -> ReplayRule? {
        guard let object = raw as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty,
              let kind = (object["kind"] as? String).flatMap(Kind.init(rawValue:)),
              let trigger = ReplayTrigger.parse(object["trigger"])
        else { return nil }
        return ReplayRule(
            id: id,
            kind: kind,
            trigger: trigger,
            beforeSeconds: min(max(intValue(object["beforeSeconds"]) ?? 0, 0), 120),
            afterSeconds: min(max(intValue(object["afterSeconds"]) ?? 0, 0), 300)
        )
    }
}

extension ReplayTrigger {
    static func parse(_ raw: Any?) -> ReplayTrigger? {
        guard let object = raw as? [String: Any], let type = object["type"] as? String else { return nil }
        switch type {
        case "page_view":
            return UrlRule.parse(object["url"]).map(ReplayTrigger.pageView)
        case "event":
            guard let name = object["name"] as? String, !name.isEmpty else { return nil }
            return .event(name)
        case "signal":
            guard let signal = (object["signal"] as? String).flatMap(BehaviorSignal.init(rawValue:)) else { return nil }
            // A url that is present but malformed would widen the rule: drop it.
            if object["url"] != nil, !(object["url"] is NSNull) {
                guard let url = UrlRule.parse(object["url"]) else { return nil }
                return .signal(signal, url)
            }
            return .signal(signal, nil)
        case "survey_answered":
            return .surveyAnswered
        case "feedback_submitted":
            return .feedbackSubmitted
        default:
            return nil
        }
    }
}

extension UrlRule {
    static func parse(_ raw: Any?) -> UrlRule? {
        guard let object = raw as? [String: Any],
              let match = (object["match"] as? String).flatMap(Match.init(rawValue:)),
              let value = object["value"] as? String
        else { return nil }
        return UrlRule(match: match, value: value)
    }
}

extension MaskingConfig {
    /// Anything malformed reads as the default (`moderate`), never as less.
    static func parse(_ raw: Any?) -> MaskingConfig {
        guard let object = raw as? [String: Any] else { return .default }
        let preset = (object["preset"] as? String).flatMap(MaskingPreset.init(rawValue:)) ?? .moderate
        func identifiers(_ key: String) -> Set<String> {
            Set((object[key] as? [Any] ?? []).compactMap { $0 as? String }.filter { !$0.isEmpty })
        }
        return MaskingConfig(preset: preset, maskIdentifiers: identifiers("maskSelectors"), blockIdentifiers: identifiers("blockSelectors"))
    }
}

extension FrameSettings {
    /// Clamped to the contract's limits; nil when absent (no native replay).
    static func parse(_ raw: Any?) -> FrameSettings? {
        guard let object = raw as? [String: Any] else { return nil }
        var s = FrameSettings()
        if let v = intValue(object["shortSide"]) { s.shortSide = min(max(v, 120), 480) }
        if let v = doubleValue(object["quality"]) { s.quality = min(max(v, 0.1), 1) }
        if let v = doubleValue(object["idleFps"]) { s.idleFps = min(max(v, 0.2), 2) }
        if let v = doubleValue(object["activeFps"]) { s.activeFps = min(max(v, s.idleFps), 2) }
        if let v = doubleValue(object["chunkSeconds"]) { s.chunkSeconds = min(max(v, 1), 30) }
        if let v = intValue(object["bufferBytes"]) { s.bufferBytes = min(max(v, 0), 16 * 1024 * 1024) }
        return s
    }
}

extension HeatmapConfig {
    static func parse(_ raw: Any?) -> HeatmapConfig? {
        guard let object = raw as? [String: Any] else { return nil }
        let heatmaps: [Heatmap] = (object["heatmaps"] as? [Any] ?? []).compactMap { entry in
            guard let h = entry as? [String: Any],
                  let id = h["id"] as? String, !id.isEmpty,
                  let url = UrlRule.parse(h["url"])
            else { return nil }
            let sample = min(max(doubleValue(h["sample"]) ?? 0, 0), 1)
            return Heatmap(id: id, url: url, sample: sample)
        }
        guard !heatmaps.isEmpty else { return nil }
        var snapshot: Snapshot?
        if let s = object["snapshot"] as? [String: Any],
           let heatmapId = s["heatmapId"] as? String,
           let device = s["device"] as? String,
           let ticket = s["ticket"] as? String, !ticket.isEmpty
        {
            snapshot = Snapshot(heatmapId: heatmapId, device: device, ticket: ticket, masking: MaskingConfig.parse(s["masking"]))
        }
        return HeatmapConfig(
            heatmaps: heatmaps,
            segmentTraits: (object["segmentTraits"] as? [Any] ?? []).compactMap { $0 as? String }.prefix(5).map { $0 },
            newVisitor: object["newVisitor"] as? Bool ?? false,
            snapshot: snapshot
        )
    }
}

/// A JSON number as an Int (values come from `JSONValue.foundation`:
/// Bool, Int, Double, String, arrays, dictionaries, NSNull).
private func intValue(_ raw: Any?) -> Int? {
    if raw is Bool { return nil }
    if let int = raw as? Int { return int }
    if let double = raw as? Double, double.isFinite, abs(double) < 1e15 { return Int(double.rounded()) }
    return nil
}

private func doubleValue(_ raw: Any?) -> Double? {
    if raw is Bool { return nil }
    if let int = raw as? Int { return Double(int) }
    if let double = raw as? Double, double.isFinite { return double }
    return nil
}

/// Any JSON value, decoded so the lenient parsers above can walk it.
enum JSONValue: Decodable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Int.self) {
            self = .int(v)
        } else if let v = try? c.decode(Double.self) {
            self = .double(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode([JSONValue].self) {
            self = .array(v)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    /// Swift values: Bool, Int, Double, String, [Any], [String: Any], NSNull.
    var foundation: Any {
        switch self {
        case .null: return NSNull()
        case let .bool(v): return v
        case let .int(v): return v
        case let .double(v): return v
        case let .string(v): return v
        case let .array(v): return v.map(\.foundation)
        case let .object(v): return v.mapValues(\.foundation)
        }
    }
}
