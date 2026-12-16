import AppKit
import SwiftUI

@MainActor
enum PhotoTheme {
    // The distributed app embeds these files directly, SwiftPM uses its resource bundle.
    private static func resource(_ name: String, _ ext: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: ext)
            ?? Bundle.module.url(forResource: name, withExtension: ext)
    }

    private static let frames: [ColorScheme: UKFrame] = {
        guard let palette = resource("designs", "json").flatMap({ try? Data(contentsOf: $0) }),
              let artwork = resource("artwork", "json").flatMap({ try? Data(contentsOf: $0) }) else { return [:] }
        var result: [ColorScheme: UKFrame] = [:]
        for (scheme, key) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            if let design = UKDesign(data: palette, key: "lens", theme: key) {
                result[scheme] = UKFrame(artwork: artwork, design: design, key: "lens")
            }
        }
        return result
    }()

    static func frame(for scheme: ColorScheme) -> UKFrame? { frames[scheme] }

    static let github: NSImage? = {
        let image = resource("github", "svg").flatMap { NSImage(contentsOf: $0) }
        image?.isTemplate = true
        return image
    }()
}
