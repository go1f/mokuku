import Foundation

/// 跨平台可持久化的全局热键修饰键位集合。
public struct HotkeyModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let command = HotkeyModifiers(rawValue: 1 << 0)
    public static let control = HotkeyModifiers(rawValue: 1 << 1)
    public static let option  = HotkeyModifiers(rawValue: 1 << 2)
    public static let shift   = HotkeyModifiers(rawValue: 1 << 3)

    /// 对应 Carbon HIToolbox 的修饰键掩码。
    public var carbonFlags: UInt32 {
        var flags: UInt32 = 0
        if contains(.command) { flags |= 256 }   // cmdKey
        if contains(.shift)   { flags |= 512 }   // shiftKey
        if contains(.option)  { flags |= 2048 }  // optionKey
        if contains(.control) { flags |= 4096 }  // controlKey
        return flags
    }

    /// 按 macOS 习惯顺序拼装的修饰键符号：`⌃⌥⇧⌘`。
    public var displaySymbols: String {
        displayTokens.joined()
    }

    /// 独立的按键芯片序列，例如 `["⌃", "⌥", "⌘"]`。
    public var displayTokens: [String] {
        var out: [String] = []
        if contains(.control) { out.append("⌃") }
        if contains(.option)  { out.append("⌥") }
        if contains(.shift)   { out.append("⇧") }
        if contains(.command) { out.append("⌘") }
        return out
    }
}

/// 可序列化的快捷键定义（macOS 虚拟键码 + 修饰键）。
public struct HotkeySpec: Codable, Equatable, Hashable, Sendable {
    public var keyCode: UInt32
    public var modifiers: HotkeyModifiers

    public init(keyCode: UInt32, modifiers: HotkeyModifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    /// 至少含一个修饰键，且键码在 macOS 标准虚拟键码范围内。
    public var isValid: Bool {
        !modifiers.isEmpty && keyCode <= 126
    }

    /// 可读的按键标签，例如 `⌃⌘←` 或 `⇧⌘C`。
    public var displayString: String {
        modifiers.displaySymbols + Self.keyLabel(for: keyCode)
    }

    /// 独立按键芯片数组，用于留白充足的按键帽渲染。
    public var displayTokens: [String] {
        modifiers.displayTokens + [Self.keyLabel(for: keyCode)]
    }

    /// 带呼吸感间距的字符串，例如 `⌃ ⌥ ⌘ →`。
    public var spacedDisplayString: String {
        displayTokens.joined(separator: " ")
    }

    public static func keyLabel(for keyCode: UInt32) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36: return "↩"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "Tab"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "⌫"
        case 53: return "Esc"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 109: return "F10"
        case 111: return "F12"
        case 117: return "⌦"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "#\(keyCode)"
        }
    }

    // MARK: - 预设快捷键
    public static let cmdCtrlLeft     = HotkeySpec(keyCode: 123, modifiers: [.command, .control])
    public static let cmdCtrlRight    = HotkeySpec(keyCode: 124, modifiers: [.command, .control])
    public static let cmdCtrlUp       = HotkeySpec(keyCode: 126, modifiers: [.command, .control])
    public static let cmdCtrlDown     = HotkeySpec(keyCode: 125, modifiers: [.command, .control])
    public static let cmdCtrlC        = HotkeySpec(keyCode: 8,   modifiers: [.command, .control])
    public static let cmdCtrlZ        = HotkeySpec(keyCode: 6,   modifiers: [.command, .control])
    public static let cmdCtrlOptLeft  = HotkeySpec(keyCode: 123, modifiers: [.command, .control, .option])
    public static let cmdCtrlOptRight = HotkeySpec(keyCode: 124, modifiers: [.command, .control, .option])
    public static let cmdShiftC       = HotkeySpec(keyCode: 8,   modifiers: [.command, .shift])
    public static let optTab          = HotkeySpec(keyCode: 48,  modifiers: [.option])
}
