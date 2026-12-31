#if os(macOS)
import AppKit
import Carbon.HIToolbox
import FritCore

/// 特殊键沿用固定名称，其余键按当前输入源显示，读取失败时回退到 ANSI 键名。
@MainActor
public enum KeyboardLayout {
    public static func name(for keyCode: UInt32) -> String? {
        guard !KeyCodeNames.isLayoutIndependent(keyCode), let code = UInt16(exactly: keyCode) else {
            return KeyCodeNames.name(for: keyCode)
        }
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return KeyCodeNames.name(for: keyCode)
        }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        // property 和 bytes 都是借用的指针，译完键名之前须保留输入源和布局数据。
        defer { withExtendedLifetime((source, data)) {} }
        guard let bytes = CFDataGetBytePtr(data) else {
            return KeyCodeNames.name(for: keyCode)
        }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var deadKeyState: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let status = UCKeyTranslate(
            layout,
            code,
            UInt16(kUCKeyActionDisplay),
            0,
            UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysMask),
            &deadKeyState,
            characters.count,
            &length,
            &characters
        )
        guard status == OSStatus(noErr), length > 0 else {
            return KeyCodeNames.name(for: keyCode)
        }
        let string = String(utf16CodeUnits: characters, count: length).uppercased()
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? KeyCodeNames.name(for: keyCode) : trimmed
    }

    public static func displayString(for combo: KeyCombo) -> String {
        combo.displayString(keyName: name(for: combo.keyCode))
    }

    public static func modifiers(from flags: NSEvent.ModifierFlags) -> KeyModifiers {
        var modifiers: KeyModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return modifiers
    }
}
#endif
