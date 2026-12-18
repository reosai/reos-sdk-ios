import CoreText
import UIKit

/// Reads the files of a font the app carries and puts them as the page takes
/// them (`hello` `siteFont` and `titleFont`): our page is on another origin and
/// cannot load from the app. Blocking.
enum LookFonts {
    static let maxFiles = 4
    static let maxBytes = 1_000_000

    /// nil when nothing of it could be read: a font of the system, which the
    /// page finds by its name, or one nobody has.
    static func read(_ family: String, files: [ReosFontFile], titleWeight: Int?) -> [String: Any]? {
        let faces: [(weight: String, source: ReosFontFile.Source)]
        if files.isEmpty {
            faces = registered(family, titleWeight: titleWeight)
        } else {
            faces = files.prefix(maxFiles).map { (String($0.weight), $0.source) }
        }
        var left = maxBytes
        var out: [[String: Any]] = []
        for face in faces {
            guard let data = load(face.source, upTo: left), isFont(data) else {
                Log.warning("setLook: a file of the font \"\(family)\" could not be read, is no font, or is too big")
                continue
            }
            left -= data.count
            out.append(["weight": face.weight, "data": data.base64EncodedString()])
        }
        guard !out.isEmpty else { return nil }
        return ["of": family, "family": family, "stack": "system-ui, sans-serif", "faces": out]
    }

    /// The upright files of a font the app registered, by its family or
    /// PostScript name. One of the system's own is left to the page.
    private static func registered(_ name: String, titleWeight: Int?) -> [(weight: String, source: ReosFontFile.Source)] {
        var family = name
        if UIFont.fontNames(forFamilyName: name).isEmpty {
            guard let font = UIFont(name: name, size: 16) else { return [] }
            family = font.familyName
        }
        let attributes = [kCTFontFamilyNameAttribute: family] as CFDictionary
        let wanted = CTFontDescriptorCreateWithAttributes(attributes)
        let matches = CTFontDescriptorCreateMatchingFontDescriptors(wanted, nil) as? [CTFontDescriptor] ?? []
        var found: [(weight: Int, url: URL)] = []
        for match in matches {
            guard let url = CTFontDescriptorCopyAttribute(match, kCTFontURLAttribute) as? URL, isOurs(url) else { continue }
            let traits = CTFontDescriptorCopyAttribute(match, kCTFontTraitsAttribute) as? [String: Any] ?? [:]
            let symbolic = (traits[kCTFontSymbolicTrait as String] as? NSNumber)?.uint32Value ?? 0
            // `kCTFontTraitItalic`
            let isItalic = symbolic & 1 != 0
            if isItalic { continue }
            let weight = (traits[kCTFontWeightTrait as String] as? NSNumber)?.doubleValue ?? 0
            found.append((cssWeight(weight), url))
        }
        let files = Set(found.map(\.url))
        if files.count == 1, found.count > 1, let file = files.first {
            // One variable file that holds them all.
            return [("100 900", .url(file))]
        }
        return pick(found, titleWeight: titleWeight).map { (String($0.weight), .url($0.url)) }
    }

    /// The weights our pages draw in, nearest first, each file once.
    static func pick(_ found: [(weight: Int, url: URL)], titleWeight: Int?) -> [(weight: Int, url: URL)] {
        var picked: [(weight: Int, url: URL)] = []
        for weight in [400, titleWeight ?? 600, 600, 500] {
            let nearest = found.min { abs($0.weight - weight) < abs($1.weight - weight) }
            guard let nearest, !picked.contains(where: { $0.url == nearest.url }) else { continue }
            picked.append(nearest)
        }
        return picked
    }

    /// The nearest CSS weight of a `kCTFontWeightTrait`.
    static func cssWeight(_ trait: Double) -> Int {
        let steps: [(Double, Int)] = [
            (-0.8, 100), (-0.6, 200), (-0.4, 300), (0, 400), (0.23, 500), (0.3, 600), (0.4, 700), (0.56, 800), (0.62, 900),
        ]
        let nearest = steps.min { abs($0.0 - trait) < abs($1.0 - trait) }
        return nearest?.1 ?? 400
    }

    /// In the app or what it stored, not a font of the system.
    private static func isOurs(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().path
        let homes = [Bundle.main.bundleURL, URL(fileURLWithPath: NSHomeDirectory())]
        return homes.contains { path.hasPrefix($0.resolvingSymlinksInPath().path + "/") }
    }

    private static func load(_ source: ReosFontFile.Source, upTo most: Int) -> Data? {
        switch source {
        case let .data(data):
            return data.count <= most ? data : nil
        case let .url(url):
            guard url.isFileURL else { return nil }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values?.fileSize, size <= most else { return nil }
            return try? Data(contentsOf: url)
        }
    }

    /// By its first bytes: a collection (`.ttc`) is nothing a page can load.
    static func isFont(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let tag = [UInt8](data.prefix(4))
        let known = ["OTTO", "true", "wOFF", "wOF2"].map { [UInt8]($0.utf8) }
        return tag == [0, 1, 0, 0] || known.contains(tag)
    }
}
