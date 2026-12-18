import AVFoundation
import ReplayKit
import UIKit

/// `SdkCapability`. A capability is advertised only
/// when it works right now: the OS supports it, the hardware exists and the
/// host app declared what the OS requires. Asking for camera or microphone
/// access without the Info.plist usage string kills the host app, so these
/// checks are what keeps `requestPermission` and `getUserMedia` safe.
///
/// `recording.*` (app-window recording): `recording.screen` on iPhone and
/// iPad (not an iOS app running on a Mac), `.microphone` / `.camera` when the
/// host declared that usage. ReplayKit can turn unavailable at any time
/// (AirPlay mirroring, restrictions), so `live` drops `recording.*` while it is.
enum Capabilities {
    static func current(bundle: Bundle = .main) -> [String] {
        var list = [
            "presentation.sheet", "presentation.fullscreen", "presentation.overlay", "presentation.hidden",
            "screenshot", "screenshot.upload",
            "fileUpload", "externalUrl",
        ]
        if Permissions.isDeclared(.microphone, bundle: bundle), Permissions.hardwareExists(.microphone) {
            list += ["permission.microphone", "webrtc.microphone"]
        }
        if Permissions.isDeclared(.camera, bundle: bundle), Permissions.hardwareExists(.camera) {
            list += ["permission.camera", "webrtc.camera"]
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            list.append("haptic")
        }
        if !ProcessInfo.processInfo.isiOSAppOnMac {
            list.append("recording.screen")
            if Permissions.isDeclared(.microphone, bundle: bundle) { list.append("recording.microphone") }
            if Permissions.isDeclared(.camera, bundle: bundle),
               AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) != nil {
                list.append("recording.camera")
            }
        }
        return list
    }

    /// `list` without `recording.*` while ReplayKit cannot record. Main thread.
    static func live(_ list: [String], recordingAvailable: Bool = RPScreenRecorder.shared().isAvailable) -> [String] {
        recordingAvailable ? list : list.filter { !$0.hasPrefix("recording.") }
    }
}

enum PermissionKind: String {
    case camera, microphone

    var mediaType: AVMediaType { self == .camera ? .video : .audio }
    var usageKey: String { self == .camera ? "NSCameraUsageDescription" : "NSMicrophoneUsageDescription" }
}

enum Permissions {
    static func isDeclared(_ kind: PermissionKind, bundle: Bundle = .main) -> Bool {
        guard let text = bundle.object(forInfoDictionaryKey: kind.usageKey) as? String else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func hardwareExists(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .camera:
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) != nil
                || AVCaptureDevice.default(for: .video) != nil
        case .microphone:
            // Every iPhone and iPad has one; the simulator routes the Mac's.
            return true
        }
    }

    /// `granted | denied | undetermined | unavailable`.
    static func status(_ kind: PermissionKind, bundle: Bundle = .main) -> String {
        guard isDeclared(kind, bundle: bundle), hardwareExists(kind) else { return "unavailable" }
        switch AVCaptureDevice.authorizationStatus(for: kind.mediaType) {
        case .authorized: return "granted"
        case .notDetermined: return "undetermined"
        case .denied, .restricted: return "denied"
        @unknown default: return "denied"
        }
    }

    /// Shows the OS prompt only when undetermined; never opens Settings.
    /// Completion on the main thread.
    static func request(_ kind: PermissionKind, prompt: Bool, completion: @escaping (String) -> Void) {
        let current = status(kind)
        guard prompt, current == "undetermined" else {
            completion(current)
            return
        }
        AVCaptureDevice.requestAccess(for: kind.mediaType) { _ in
            DispatchQueue.main.async { completion(status(kind)) }
        }
    }
}
