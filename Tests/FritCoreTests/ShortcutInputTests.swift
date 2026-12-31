import XCTest
@testable import FritCore

final class ShortcutInputTests: XCTestCase {
    func testOnlyUnmodifiedEscapeAndDeleteAreCommands() {
        for code: UInt32 in [0x35, 0x33, 0x75] {
            let bare = KeyCombo(keyCode: code, modifiers: [])
            let modified = KeyCombo(keyCode: code, modifiers: .command)
            XCTAssertEqual(ShortcutInput(bare, osMajorVersion: 15, minimum: .commandOrControl),
                           code == 0x35 ? .cancel : .clear)
            XCTAssertEqual(ShortcutInput(modified, osMajorVersion: 15, minimum: .commandOrControl), .record(modified))
        }
    }

    func testRecordingUsesTheAppsModifierRuleAndOSVersion() {
        let option = KeyCombo(keyCode: 0, modifiers: .option)
        let shift = KeyCombo(keyCode: 0, modifiers: .shift)
        XCTAssertEqual(ShortcutInput(option, osMajorVersion: 14, minimum: .commandOptionOrControl), .record(option))
        XCTAssertEqual(ShortcutInput(option, osMajorVersion: 15, minimum: .any), .reject(.needsCommandOrControl))
        XCTAssertEqual(ShortcutInput(option, osMajorVersion: 14, minimum: .commandOrControl), .reject(.needsCommandOrControl))
        XCTAssertEqual(ShortcutInput(shift, osMajorVersion: 14, minimum: .commandOptionOrControl), .reject(.needsModifier))
        XCTAssertEqual(ShortcutInput(shift, osMajorVersion: 14, minimum: .any), .record(shift))
    }
}
