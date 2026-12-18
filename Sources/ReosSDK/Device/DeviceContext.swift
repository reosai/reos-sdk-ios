import UIKit

/// `NativeContext`.
struct NativeContext: Encodable, Equatable {
    struct App: Encodable, Equatable { let id: String; let version: String; let build: String }
    struct OS: Encodable, Equatable { let name: String; let version: String }
    struct Device: Encodable, Equatable { let model: String; let type: String }
    struct Screen: Encodable, Equatable { let width: Double; let height: Double; let scale: Double }
    struct Insets: Encodable, Equatable { let top: Double; let right: Double; let bottom: Double; let left: Double }

    let locale: String
    let preferredLanguages: [String]
    let timezone: String
    let app: App
    let os: OS
    let device: Device
    let screen: Screen
    let safeArea: Insets
    let colorScheme: String
    let reduceMotion: Bool
    let sdkVersion: String
    let bridgeVersion: Int
}

/// What does not change while the process runs, read once on the main thread.
struct StaticDeviceInfo: Equatable {
    let app: InitRequest.App
    let model: String
    let osName: String
    let osVersion: String
    let deviceType: String
    let capabilities: [String]

    static func current() -> StaticDeviceInfo {
        let bundle = Bundle.main
        let idiom = UIDevice.current.userInterfaceIdiom
        return StaticDeviceInfo(
            app: InitRequest.App(
                id: bundle.bundleIdentifier ?? "",
                version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
                build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
            ),
            model: modelIdentifier(),
            osName: idiom == .pad ? "iPadOS" : "iOS",
            osVersion: UIDevice.current.systemVersion,
            deviceType: idiom == .pad ? "tablet" : "phone",
            capabilities: Capabilities.current()
        )
    }

    var initDevice: InitRequest.Device { InitRequest.Device(model: model, osVersion: osVersion, type: deviceType) }

    /// `iPhone16,1`; on the simulator the model it simulates.
    static func modelIdentifier() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty {
            return simulated
        }
        var info = utsname()
        uname(&info)
        let identifier = withUnsafeBytes(of: &info.machine) { raw -> String in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        return identifier.isEmpty ? UIDevice.current.model : identifier
    }
}

enum DeviceContext {
    /// BCP 47 for `init` and the bridge: `setLocale`, else the app's locale.
    static func localeTag(_ override: Locale?) -> String {
        let locale = override ?? Locale.current
        var identifier = locale.identifier
        if let at = identifier.firstIndex(of: "@") { identifier = String(identifier[..<at]) }
        identifier = identifier.replacingOccurrences(of: "_", with: "-")
        return identifier.isEmpty ? "en" : identifier
    }

    /// Main thread. `window` gives the safe area and colour scheme of what
    /// the user sees; nil falls back to the screen.
    static func current(staticInfo: StaticDeviceInfo, localeOverride: Locale?, window: UIWindow?) -> NativeContext {
        let screen = window?.windowScene?.screen ?? UIScreen.main
        let insets = window?.safeAreaInsets ?? .zero
        let style = window?.traitCollection.userInterfaceStyle ?? UITraitCollection.current.userInterfaceStyle
        return NativeContext(
            locale: localeTag(localeOverride),
            preferredLanguages: Array(Locale.preferredLanguages.prefix(10)),
            timezone: TimeZone.current.identifier,
            app: NativeContext.App(id: staticInfo.app.id, version: staticInfo.app.version, build: staticInfo.app.build),
            os: NativeContext.OS(name: staticInfo.osName, version: staticInfo.osVersion),
            device: NativeContext.Device(model: staticInfo.model, type: staticInfo.deviceType),
            screen: NativeContext.Screen(
                width: Double(screen.bounds.width),
                height: Double(screen.bounds.height),
                scale: Double(screen.scale)
            ),
            safeArea: NativeContext.Insets(
                top: Double(insets.top), right: Double(insets.right), bottom: Double(insets.bottom), left: Double(insets.left)
            ),
            colorScheme: style == .dark ? "dark" : "light",
            reduceMotion: UIAccessibility.isReduceMotionEnabled,
            sdkVersion: SDKInfo.version,
            bridgeVersion: SDKInfo.bridgeVersion
        )
    }
}
