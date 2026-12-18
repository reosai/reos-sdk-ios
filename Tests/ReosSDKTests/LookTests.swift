@testable @_spi(ReosWrapper) import ReosSDK
import UIKit
import XCTest

private func frameJSON(_ surface: String, _ more: [String: Any] = [:]) -> [String: Any] {
    var json: [String: Any] = [
        "surface": surface, "page": "#eeeeee", "text": "#111111", "button": "#2f5d43", "buttonText": "#ffffff",
        "recording": "#ff3b30", "accent": "#2f5d43", "line": "#dddddd", "buttonRadius": 9999, "dim": 0.4,
    ]
    for (key, value) in more { json[key] = value }
    return json
}

final class ReosLookTests: XCTestCase {
    func testSaysWhatTheWebSDKTakesAndNothingThatWasNotSet() {
        var look = ReosLook()
        look.brand = "#2f5d43"
        look.buttons = .pill
        look.shadow = .off
        look.radius = 0
        look.font = "Poppins"
        look.dark.background = "#14201a"
        look.texts = ["en": ["send": "Off it goes"]]
        let expected: [String: Any] = [
            "brand": "#2f5d43", "buttons": "pill", "shadow": "none", "radius": 0, "font": "Poppins",
            "dark": ["background": "#14201a"], "texts": ["en": ["send": "Off it goes"]],
        ]
        XCTAssertEqual(look.json as NSDictionary, expected as NSDictionary)
        XCTAssertTrue(ReosLook().json.isEmpty)
    }

    func testKeepsEveryFieldAWrapperHandsOver() throws {
        let look = try XCTUnwrap(ReosLook(json: ##"{"brand":"#123456","font":"Poppins","later":{"a":1}}"##))
        XCTAssertEqual(look.font, "Poppins")
        XCTAssertEqual(look.json["brand"] as? String, "#123456")
        XCTAssertNotNil(look.json["later"])
        XCTAssertNil(ReosLook(json: "[]"))
        XCTAssertNil(ReosLook(json: "no"))
    }
}

final class NativeFrameTests: XCTestCase {
    private var frames: NativeFrames? {
        NativeFrames.parse(["theme": "auto", "light": frameJSON("#fff8ec"), "dark": frameJSON("#14201a")])
    }

    func testWhatNobodyChoseStaysTheSDKsOwn() throws {
        let frame = try XCTUnwrap(NativeFrame.parse(frameJSON("#fff8ec")))
        XCTAssertEqual(frame.surface, UIColor(reosHex: "#fff8ec"))
        XCTAssertNil(frame.radius)
        XCTAssertEqual(frame.borderWidth, 0)
        XCTAssertEqual(frame.shadow, .soft)
        XCTAssertEqual(frame.margin, NativeFrame.own.margin)
        XCTAssertEqual(frame.buttonRadius, NativeFrame.pillRadius)
    }

    func testFollowsEveryChoiceWithinBounds() throws {
        let frame = try XCTUnwrap(NativeFrame.parse(frameJSON("#fff8ec", [
            "radius": 4000, "border": ["width": 2, "color": "#112233"], "shadow": "none", "spacing": "roomy",
        ])))
        XCTAssertEqual(frame.radius, 40)
        XCTAssertEqual(frame.borderWidth, 2)
        XCTAssertEqual(frame.borderColor, UIColor(reosHex: "#112233"))
        XCTAssertEqual(frame.shadow, NativeFrame.Shadow.none)
        XCTAssertEqual(frame.margin, 16)
    }

    func testAColorThatIsNoneRefusesTheWholeFrame() {
        XCTAssertNil(NativeFrame.parse(frameJSON("red")))
        XCTAssertNil(NativeFrame.parse(nil))
        XCTAssertNil(NativeFrames.parse(["light": frameJSON("#ffffff")]))
    }

    func testTheStatusBarReadsOnThePageAndTheGrabberOnTheSheet() throws {
        let frame = try XCTUnwrap(NativeFrame.parse(frameJSON("#14201a")))
        XCTAssertEqual(frame.interfaceStyle(.fullscreen), .light)
        XCTAssertEqual(frame.interfaceStyle(.sheet), .dark)
        XCTAssertEqual(NativeFrame.own.interfaceStyle(.fullscreen), .unspecified)

        var request = PresentationRequest.initial(.fullscreen)
        let modal = ModalWebViewController(content: UIView(), request: request, look: frame)
        XCTAssertEqual(modal.preferredStatusBarStyle, .darkContent)
        var dark = frame
        dark.page = .black
        request.dismissible = false
        modal.configure(request, look: dark)
        XCTAssertEqual(modal.preferredStatusBarStyle, .lightContent)
        XCTAssertEqual(modal.view.backgroundColor, .black)
    }

    func testAChannelLookThatChangesUnderAPageWaitsUntilThePageCloses() throws {
        var cache = FrameCache()
        cache.channelChanged(frames, pageOpen: false)
        let drawn = try XCTUnwrap(NativeFrame.parse(frameJSON("#010203")))
        cache.drew(drawn, night: false)
        let next = try XCTUnwrap(NativeFrames.parse(["theme": "light", "light": frameJSON("#0a0b0c"), "dark": frameJSON("#14201a")]))
        cache.channelChanged(next, pageOpen: true)
        XCTAssertEqual(cache.frame(look: nil, night: false).surface, UIColor(reosHex: "#010203"), "the open page keeps what it drew")
        cache.lookSet()
        cache.drew(drawn, night: false)
        cache.pageClosed()
        XCTAssertEqual(cache.frame(look: nil, night: false).surface, UIColor(reosHex: "#0a0b0c"), "the next page starts from the new channel")
    }

    func testALookSetInCodeDropsWhatPagesDrew() throws {
        var cache = FrameCache()
        cache.channelChanged(frames, pageOpen: false)
        let drawn = try XCTUnwrap(NativeFrame.parse(frameJSON("#010203")))
        cache.drew(drawn, night: false)
        XCTAssertFalse(cache.channelChanged(frames, pageOpen: false))
        cache.pageClosed()
        XCTAssertEqual(cache.frame(look: nil, night: false).surface, UIColor(reosHex: "#010203"))
        cache.lookSet()
        XCTAssertEqual(cache.frame(look: nil, night: false).surface, UIColor(reosHex: "#fff8ec"))
    }

    func testBeforeAPageTheChannelsLookShows() {
        let light = UIColor(reosHex: "#fff8ec")
        let dark = UIColor(reosHex: "#14201a")
        XCTAssertEqual(NativeFrames.before(frames, look: nil, night: false).surface, light)
        XCTAssertEqual(NativeFrames.before(frames, look: nil, night: true).surface, dark)
        var look = ReosLook()
        look.theme = .light
        XCTAssertEqual(NativeFrames.before(frames, look: AppLook(look), night: true).surface, light)
        XCTAssertEqual(NativeFrames.before(nil, look: nil, night: true), .own)
    }

    func testBeforeAPageTheAppsOwnBackgroundGoesFirst() {
        var look = ReosLook()
        look.background = "#abcdef"
        look.radius = 4
        let mine = NativeFrames.before(frames, look: AppLook(look), night: false)
        XCTAssertEqual(mine.page, UIColor(reosHex: "#abcdef"))
        XCTAssertEqual(mine.radius, 4)
        XCTAssertEqual(
            NativeFrames.before(frames, look: AppLook(look), night: true).surface, UIColor(reosHex: "#14201a"),
            "no dark one given: the channel's"
        )
        look.dark.background = "#010203"
        XCTAssertEqual(NativeFrames.before(frames, look: AppLook(look), night: true).surface, UIColor(reosHex: "#010203"))
    }

    func testTheCardTakesTheFrame() throws {
        let frame = try XCTUnwrap(NativeFrame.parse(frameJSON("#fff8ec", ["radius": 3, "shadow": "none"])))
        let card = OverlayCardView()
        card.setContent(UIView())
        card.style(frame, background: nil, border: 2)
        let clip = try XCTUnwrap(card.subviews.first)
        XCTAssertEqual(clip.layer.cornerRadius, 3)
        XCTAssertEqual(clip.layer.borderWidth, 2)
        XCTAssertEqual(clip.backgroundColor, frame.surface)
        XCTAssertEqual(card.layer.shadowOpacity, 0)
    }
}

final class LookFontsTests: XCTestCase {
    func testTellsAFontFileFromAnythingElse() {
        let rest = Data(count: 20)
        XCTAssertTrue(LookFonts.isFont(Data([0, 1, 0, 0]) + rest))
        XCTAssertTrue(LookFonts.isFont(Data("wOF2".utf8) + rest))
        XCTAssertFalse(LookFonts.isFont(Data("ttcf".utf8) + rest))
        XCTAssertFalse(LookFonts.isFont(Data()))
    }

    func testReadsGivenFilesAndLeavesOutWhatIsNoFont() throws {
        let font = Data([0, 1, 0, 0]) + Data(count: 40)
        let files = [ReosFontFile(data: font, weight: 600), ReosFontFile(data: Data("hello, I am text".utf8))]
        let read = try XCTUnwrap(LookFonts.read("Moon", files: files, titleWeight: nil))
        XCTAssertEqual(read["of"] as? String, "Moon")
        let faces = try XCTUnwrap(read["faces"] as? [[String: Any]])
        XCTAssertEqual(faces.count, 1)
        XCTAssertEqual(faces[0]["weight"] as? String, "600")
        XCTAssertEqual(faces[0]["data"] as? String, font.base64EncodedString())
        let big = ReosFontFile(data: Data([0, 1, 0, 0]) + Data(count: LookFonts.maxBytes))
        XCTAssertNil(LookFonts.read("Moon", files: [big], titleWeight: nil))
    }

    func testLeavesTheSystemsFontsToThePage() {
        XCTAssertNil(LookFonts.read("Georgia", files: [], titleWeight: nil))
        XCTAssertNil(LookFonts.read("No such font", files: [], titleWeight: nil))
    }

    func testPicksTheWeightsThePagesDrawIn() {
        let url = { (name: String) in URL(fileURLWithPath: "/\(name).ttf") }
        let found = [(weight: 100, url: url("a")), (weight: 400, url: url("b")), (weight: 700, url: url("c")), (weight: 900, url: url("d"))]
        XCTAssertEqual(LookFonts.pick(found, titleWeight: 800).map(\.weight), [400, 700])
        XCTAssertEqual(LookFonts.pick([(weight: 400, url: url("b"))], titleWeight: nil).count, 1)
        XCTAssertEqual(LookFonts.cssWeight(0), 400)
        XCTAssertEqual(LookFonts.cssWeight(0.4), 700)
    }
}
