import UIKit
import WebKit
import XCTest
@testable import ReosSDK

/// Masked frames: every preset
/// paints secure, one-time-code and card fields, marked views, channel
/// identifiers, editable fields and the keyboard before the JPEG exists;
/// `moderate` adds web views; `strict` draws a wireframe with no pixel of
/// the app. Also the target of a tap, the screen name, and the main-thread
/// cost of one frame.
final class BehaviorRenderTests: XCTestCase {
    private var window: UIWindow!
    private var root: UIViewController!
    private let red = UIColor(red: 1, green: 0, blue: 0, alpha: 1)

    override func setUp() {
        super.setUp()
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        root = UIViewController()
        root.view.backgroundColor = red
        window.rootViewController = root
        window.isHidden = false
    }

    override func tearDown() {
        window.isHidden = true
        window = nil
        root = nil
        super.tearDown()
    }

    @discardableResult
    private func add<V: UIView>(_ view: V, _ frame: CGRect) -> V {
        view.frame = frame
        view.backgroundColor = red
        root.view.addSubview(view)
        return view
    }

    private struct Fixture {
        let secure: CGRect
        let otp: CGRect
        let marked: CGRect
        let identified: CGRect
        let editable: CGRect
        let web: CGRect
        let plain: CGRect
    }

    private func buildScreen() -> Fixture {
        let secure = add(UITextField(), CGRect(x: 10, y: 10, width: 150, height: 40))
        secure.isSecureTextEntry = true
        let otp = add(UITextField(), CGRect(x: 200, y: 10, width: 150, height: 40))
        otp.textContentType = .oneTimeCode
        add(UIView(), CGRect(x: 10, y: 100, width: 150, height: 60)).reosMasked = true
        add(UIView(), CGRect(x: 200, y: 100, width: 150, height: 60)).accessibilityIdentifier = "card"
        let editable = add(UITextView(), CGRect(x: 10, y: 200, width: 150, height: 60))
        editable.isEditable = true
        add(WKWebView(), CGRect(x: 200, y: 200, width: 150, height: 60))
        add(UILabel(), CGRect(x: 10, y: 400, width: 300, height: 60)).text = "Order 4242 for ann@example.com"
        root.view.layoutIfNeeded()
        return Fixture(
            secure: CGRect(x: 10, y: 10, width: 150, height: 40),
            otp: CGRect(x: 200, y: 10, width: 150, height: 40),
            marked: CGRect(x: 10, y: 100, width: 150, height: 60),
            identified: CGRect(x: 200, y: 100, width: 150, height: 60),
            editable: CGRect(x: 10, y: 200, width: 150, height: 60),
            web: CGRect(x: 200, y: 200, width: 150, height: 60),
            plain: CGRect(x: 10, y: 600, width: 300, height: 100)
        )
    }

    private func masking(_ preset: MaskingPreset) -> MaskingConfig {
        MaskingConfig(preset: preset, maskIdentifiers: ["card"], blockIdentifiers: [])
    }

    /// RGBA pixels of a rendered frame.
    private struct Pixels {
        let width: Int
        let height: Int
        let data: [UInt8]
        let sx: CGFloat
        let sy: CGFloat

        init(_ rendered: FrameRenderer.Rendered) {
            width = rendered.width
            height = rendered.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(rendered.image, in: CGRect(x: 0, y: 0, width: width, height: height))
            data = bytes
            sx = CGFloat(width) / rendered.points.width
            sy = CGFloat(height) / rendered.points.height
        }

        /// The pixel at a point (top-left origin).
        func at(_ x: CGFloat, _ y: CGFloat) -> (r: Int, g: Int, b: Int) {
            let px = min(width - 1, Int(x * sx))
            let py = min(height - 1, Int(y * sy))
            let i = (py * width + px) * 4
            return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
        }

        func isMaskGrey(_ x: CGFloat, _ y: CGFloat) -> Bool {
            let p = at(x, y)
            return abs(p.r - 128) <= 3 && abs(p.g - 128) <= 3 && abs(p.b - 128) <= 3
        }

        func isRed(_ x: CGFloat, _ y: CGFloat) -> Bool {
            let p = at(x, y)
            return p.r > 200 && p.g < 60 && p.b < 60
        }

        var hasAnyRed: Bool {
            stride(from: 0, to: data.count, by: 4).contains { data[$0] > 200 && data[$0 + 1] < 60 && data[$0 + 2] < 60 }
        }
    }

    private func render(_ preset: MaskingPreset, keyboard: CGRect? = nil) throws -> Pixels {
        let rendered = try XCTUnwrap(FrameRenderer.render(windows: [window], masking: masking(preset), shortSide: 360, keyboard: keyboard))
        return Pixels(rendered)
    }

    private func center(_ rect: CGRect) -> (CGFloat, CGFloat) { (rect.midX, rect.midY) }

    func testModeratePaintsEverySensitiveRegionBeforeEncoding() throws {
        let f = buildScreen()
        let pixels = try render(.moderate)
        for rect in [f.secure, f.otp, f.marked, f.identified, f.editable, f.web] {
            let (x, y) = center(rect)
            XCTAssertTrue(pixels.isMaskGrey(x, y), "\(rect) is painted")
        }
        let (x, y) = center(f.plain)
        XCTAssertTrue(pixels.isRed(x, y), "the rest of the app is drawn")
    }

    func testBasicLeavesWebViewsButMasksTheRest() throws {
        let f = buildScreen()
        let pixels = try render(.basic)
        for rect in [f.secure, f.otp, f.marked, f.identified, f.editable] {
            let (x, y) = center(rect)
            XCTAssertTrue(pixels.isMaskGrey(x, y), "\(rect) is painted")
        }
        let (x, y) = center(f.web)
        XCTAssertFalse(pixels.isMaskGrey(x, y), "basic does not paint web views")
    }

    func testStrictIsAWireframeWithNoPixelOfTheApp() throws {
        _ = buildScreen()
        let rendered = try XCTUnwrap(FrameRenderer.render(windows: [window], masking: masking(.strict), shortSide: 360, keyboard: nil))
        XCTAssertTrue(rendered.wireframe)
        XCTAssertFalse(Pixels(rendered).hasAnyRed, "no app pixel in a wireframe")
    }

    func testTheKeyboardIsPaintedOnEveryPreset() throws {
        _ = buildScreen()
        let keyboard = CGRect(x: 0, y: 544, width: 390, height: 300)
        for preset in [MaskingPreset.basic, .moderate] {
            let pixels = try render(preset, keyboard: keyboard)
            XCTAssertTrue(pixels.isMaskGrey(195, 700), "\(preset)")
        }
    }

    func testAFrameEncodesWithinTheLimits() throws {
        _ = buildScreen()
        let rendered = try XCTUnwrap(FrameRenderer.render(windows: [window], masking: masking(.moderate), shortSide: 360, keyboard: nil))
        XCTAssertEqual(min(rendered.width, rendered.height), 360)
        let jpeg = try XCTUnwrap(FrameRenderer.jpeg(rendered.image, quality: 0.6, maxBytes: FramesContainer.frameMaxBytes))
        XCTAssertLessThanOrEqual(jpeg.count, FramesContainer.frameMaxBytes)
        XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8])
        XCTAssertEqual(Array(jpeg.suffix(2)), [0xFF, 0xD9])
        XCTAssertEqual(Self.jpegSize(jpeg)?.0, rendered.width)
        XCTAssertEqual(Self.jpegSize(jpeg)?.1, rendered.height)
    }

    /// The SOF size, as the server reads it (`jpegSize`).
    static func jpegSize(_ data: Data) -> (Int, Int)? {
        let b = [UInt8](data)
        var i = 2
        while i + 9 < b.count {
            guard b[i] == 0xFF else { return nil }
            let marker = b[i + 1]
            let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            if (0xC0 ... 0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) {
                return (Int(b[i + 7]) << 8 | Int(b[i + 8]), Int(b[i + 5]) << 8 | Int(b[i + 6]))
            }
            i += 2 + length
        }
        return nil
    }

    // MARK: - Targets and screens

    func testATappedButtonIsDescribedWithoutItsSecrets() throws {
        let container = add(UIView(), CGRect(x: 0, y: 300, width: 390, height: 100))
        container.accessibilityIdentifier = "checkout"
        let button = UIButton(type: .system)
        button.setTitle("Pay 4242", for: .normal)
        button.frame = CGRect(x: 20, y: 10, width: 120, height: 44)
        container.addSubview(button)
        let inner = UILabel(frame: CGRect(x: 0, y: 0, width: 50, height: 20))
        button.addSubview(inner)

        let target = try XCTUnwrap(ViewInspector.target(for: inner, in: window, masking: masking(.moderate)))
        XCTAssertEqual(target.type, .button)
        XCTAssertEqual(target.interactive, true)
        XCTAssertEqual(target.label, "Pay ••••")
        XCTAssertEqual(target.path, "checkout>UIButton")
        XCTAssertEqual(target.frame, .init(x: 20, y: 310, w: 120, h: 44))

        button.isEnabled = false
        XCTAssertEqual(ViewInspector.target(for: button, in: window, masking: masking(.moderate))?.disabled, true)
        XCTAssertNil(ViewInspector.target(for: button, in: window, masking: masking(.strict))?.label)

        let field = add(UITextField(), CGRect(x: 0, y: 500, width: 200, height: 40))
        field.placeholder = "Email"
        field.text = "ann@example.com"
        let described = ViewInspector.target(for: field, in: window, masking: masking(.moderate))
        XCTAssertEqual(described?.type, .textField)
        XCTAssertEqual(described?.label, "Email", "the placeholder, never the value")

        let marked = add(UIView(), CGRect(x: 0, y: 600, width: 100, height: 40))
        marked.reosMasked = true
        let secret = UIButton(type: .system)
        secret.setTitle("Reveal", for: .normal)
        marked.addSubview(secret)
        XCTAssertNil(ViewInspector.target(for: secret, in: window, masking: masking(.basic))?.label)
    }

    func testTheVisibleScreenIsTheTopViewController() {
        final class CheckoutViewController: UIViewController {}
        final class PaymentViewController: UIViewController {}
        let nav = UINavigationController(rootViewController: CheckoutViewController())
        window.rootViewController = nav
        XCTAssertEqual(ViewInspector.visibleScreen(in: [window])?.name, "CheckoutViewController")
        nav.pushViewController(PaymentViewController(), animated: false)
        XCTAssertEqual(ViewInspector.visibleScreen(in: [window])?.name, "PaymentViewController")
        XCTAssertEqual(ViewInspector.typeName(UIHostingLike<Int>.self), "UIHostingLike")
    }

    private final class UIHostingLike<T>: UIViewController {}

    func testAScreenNameNamesOnlyTheControllerItWasGivenFor() {
        let pricing = UIViewController()
        let settings = UIViewController()
        window.rootViewController = pricing
        let claim = ScreenClaim(name: "Pricing")
        claim.bind()
        XCTAssertTrue(claim.names(pricing))
        // Capture (re)started later on another screen: the name does not move to it.
        window.rootViewController = settings
        XCTAssertFalse(claim.names(settings))

        // Given with nothing visible: the first screen seen takes it, and only it.
        let early = ScreenClaim(name: "Home")
        XCTAssertTrue(early.names(settings))
        XCTAssertFalse(early.names(pricing))
    }

    func testAWrapperScreenNameHoldsUntilTheNextOne() {
        let leaving = UIViewController()
        let arriving = UIViewController()
        window.rootViewController = leaving
        // Sent while the native push is still on its way: bound to the screen being left...
        let claim = ScreenClaim(name: "Checkout", untilReplaced: true)
        claim.bind()
        XCTAssertTrue(claim.names(leaving))
        // ...it still names the one that arrives, and any after it.
        window.rootViewController = arriving
        XCTAssertTrue(claim.names(arriving))
        XCTAssertTrue(claim.names(UIViewController()))
    }

    // MARK: - Cost

    /// Main-thread time of one frame of a list screen (draw + masks), logged,
    /// never asserted (shared runners).
    func testMeasuresTheMainThreadCostOfAFrame() throws {
        let table = UITableView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        final class Source: NSObject, UITableViewDataSource {
            func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int { 100 }
            func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
                let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
                cell.textLabel?.text = "Row \(indexPath.row)"
                cell.detailTextLabel?.text = "Detail text for row \(indexPath.row)"
                cell.imageView?.image = UIImage(systemName: "star.fill")
                return cell
            }
        }
        let source = Source()
        table.dataSource = source
        root.view.addSubview(table)
        table.reloadData()
        table.layoutIfNeeded()
        var costs: [CFTimeInterval] = []
        for _ in 0 ..< 20 {
            guard let rendered = FrameRenderer.render(windows: [window], masking: masking(.moderate), shortSide: 360, keyboard: nil) else { continue }
            costs.append(rendered.cost)
        }
        XCTAssertFalse(costs.isEmpty)
        let sorted = costs.sorted()
        let median = sorted[sorted.count / 2] * 1000
        let worst = (sorted.last ?? 0) * 1000
        print("REOS_FRAME_COST median_ms=\(String(format: "%.2f", median)) max_ms=\(String(format: "%.2f", worst)) frames=\(costs.count)")
        withExtendedLifetime(source) {}
    }
}
