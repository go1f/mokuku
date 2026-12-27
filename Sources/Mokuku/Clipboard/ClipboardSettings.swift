import Foundation
import PostureCore

/// 插件 2「剪贴板」配置存储（UserDefaults）。
@MainActor
final class ClipboardSettings: ObservableObject {
    private static let keyPrefix = "clipboardHistory."
    private let defaults: UserDefaults
    var onDidChange: (() -> Void)?

    @Published var hotkey: HotkeySpec? {
        didSet {
            if let hotkey, let data = try? JSONEncoder().encode(hotkey) {
                defaults.set(data, forKey: Self.keyPrefix + "hotkey")
            } else {
                defaults.set(Data(), forKey: Self.keyPrefix + "hotkey")
            }
            onDidChange?()
        }
    }

    @Published var maxItems: Int {
        didSet {
            guard oldValue != maxItems else { return }
            defaults.set(maxItems, forKey: Self.keyPrefix + "maxItems")
            onDidChange?()
        }
    }

    @Published var autoPasteOnSelect: Bool {
        didSet {
            guard oldValue != autoPasteOnSelect else { return }
            defaults.set(autoPasteOnSelect, forKey: Self.keyPrefix + "autoPasteOnSelect")
            onDidChange?()
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.data(forKey: Self.keyPrefix + "hotkey") {
            hotkey = raw.isEmpty ? nil : (try? JSONDecoder().decode(HotkeySpec.self, from: raw))
        } else {
            hotkey = .cmdShiftC
        }
        let savedLimit = defaults.integer(forKey: Self.keyPrefix + "maxItems")
        maxItems = savedLimit >= 10 ? savedLimit : 200
        if defaults.object(forKey: Self.keyPrefix + "autoPasteOnSelect") != nil {
            autoPasteOnSelect = defaults.bool(forKey: Self.keyPrefix + "autoPasteOnSelect")
        } else {
            autoPasteOnSelect = true
        }
    }

    func resetHotkey() {
        hotkey = .cmdShiftC
    }
}
