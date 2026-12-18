import SwiftUI
import UIKit

private var reosMaskedKey: UInt8 = 0

public extension UIView {
    /// Paints this view and everything inside it out of every screenshot
    /// (and, with recording, every frame) before it leaves the device.
    /// Password fields (`isSecureTextEntry`) are masked without this.
    var reosMasked: Bool {
        get { (objc_getAssociatedObject(self, &reosMaskedKey) as? NSNumber)?.boolValue ?? false }
        set {
            objc_setAssociatedObject(self, &reosMaskedKey, NSNumber(value: newValue), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            MaskRegistry.shared.set(self, masked: newValue)
        }
    }
}

public extension View {
    /// SwiftUI counterpart of `UIView.reosMasked`: masks this view's frame.
    func reosMasked(_ masked: Bool = true) -> some View {
        overlay(ReosMaskMarker(masked: masked).allowsHitTesting(false))
    }
}

/// An invisible view laid over the SwiftUI content; its frame is collected
/// like any marked view.
private struct ReosMaskMarker: UIViewRepresentable {
    let masked: Bool

    func makeUIView(context _: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        view.reosMasked = masked
        return view
    }

    func updateUIView(_ view: UIView, context _: Context) {
        if view.reosMasked != masked { view.reosMasked = masked }
    }
}
