import AppKit
import CoreText

enum CompanionLettering {
    static let postScriptName = "LXGWMarkerGothic-Regular"

    static let comicFontRegistered: Bool = {
        if NSFont(name: postScriptName, size: 20)?.fontName == postScriptName {
            return true
        }
        if let url = Bundle.main.url(forResource: postScriptName, withExtension: "ttf", subdirectory: "Fonts") {
            _ = CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            if NSFont(name: postScriptName, size: 20)?.fontName == postScriptName {
                return true
            }
        }
        let fallbackURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("App/Assets/Fonts/\(postScriptName).ttf")
        if FileManager.default.fileExists(atPath: fallbackURL.path) {
            _ = CTFontManagerRegisterFontsForURL(fallbackURL as CFURL, .process, nil)
            if NSFont(name: postScriptName, size: 20)?.fontName == postScriptName {
                return true
            }
        }
        return NSFont(name: postScriptName, size: 20) != nil
    }()
}
