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
