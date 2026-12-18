import Foundation

/// The identity the app gave in `identify`, persisted so later `init` calls
/// carry it.
struct StoredIdentity: Codable, Equatable {
    let userId: String
    let userHash: String?
    let traits: Props?

    var payload: UserPayload { UserPayload(userId: userId, userHash: userHash, traits: traits) }
}

/// Everything the SDK keeps on the device: the device
/// id, the persisted identity and `disabledUntil`. Not the Keychain, which
/// would survive a reinstall. Tokens never touch disk.
final class Storage {
    static let suiteName = "ai.reos.sdk"

    private enum Key {
        static let deviceId = "deviceId"
        static let identity = "identity"
        static let disabledUntil = "disabledUntil"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    static func live() -> Storage {
        Storage(defaults: UserDefaults(suiteName: suiteName) ?? .standard)
    }

    /// Lowercase UUID v4, created on first use.
    var deviceId: String {
        if let existing = defaults.string(forKey: Key.deviceId), Self.isDeviceId(existing) { return existing }
        return rotateDeviceId()
    }

    @discardableResult
    func rotateDeviceId() -> String {
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: Key.deviceId)
        return id
    }

    var identity: StoredIdentity? {
        get {
            guard let data = defaults.data(forKey: Key.identity) else { return nil }
            return try? JSONDecoder().decode(StoredIdentity.self, from: data)
        }
        set {
            if let newValue, let data = try? APIClient.encoder.encode(newValue) {
                defaults.set(data, forKey: Key.identity)
            } else {
                defaults.removeObject(forKey: Key.identity)
            }
        }
    }

    var disabledUntil: Date? {
        get { defaults.object(forKey: Key.disabledUntil) as? Date }
        set { defaults.set(newValue, forKey: Key.disabledUntil) }
    }

    static func isDeviceId(_ value: String) -> Bool {
        guard value.count == 36, value == value.lowercased(), let uuid = UUID(uuidString: value) else { return false }
        return uuid.uuidString.lowercased() == value
    }
}
