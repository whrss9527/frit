/// 本地按键监听器覆盖整个 App。只接收录入窗口仍是键盘焦点时发给它的事件。
package struct ShortcutWindow<Window: AnyObject> {
    private weak var window: Window?

    package init(_ window: Window) { self.window = window }

    package func matches(_ other: Window?) -> Bool {
        guard let window else { return false }
        return window === other
    }

    package func accepts(eventWindow: Window?, keyWindow: Window?) -> Bool {
        matches(eventWindow) && matches(keyWindow)
    }
}

/// 录入器只将无修饰键的 Esc 和删除键视为操作，带修饰键的组合走正常校验。
package enum ShortcutInput: Equatable {
    case cancel
    case clear
    case reject(KeyCombo.Problem)
    case record(KeyCombo)

    package init(_ combo: KeyCombo, osMajorVersion: Int, minimum: ModifierRequirement) {
        if combo.modifiers.isEmpty {
            switch combo.keyCode {
            case 0x35: self = .cancel; return
            case 0x33, 0x75: self = .clear; return
            default: break
            }
        }
        if let problem = combo.problem(osMajorVersion: osMajorVersion, minimum: minimum) {
            self = .reject(problem)
        } else {
            self = .record(combo)
        }
    }
}
