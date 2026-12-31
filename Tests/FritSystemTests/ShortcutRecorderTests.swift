#if os(macOS)
import AppKit
import FritCore
import SwiftUI
import XCTest
@testable import FritSystem

@MainActor
private final class RecorderCoordinator: ShortcutRecording {
    @Published var activeRecorderID: UUID?
    let osMajorVersion = 15
    var suspensions = 0
    var restorations = 0
    func suspendHotkeys() { suspensions += 1 }
    func restoreHotkeys() { restorations += 1 }
    func isHotkeyInConflict(_ combo: KeyCombo) -> Bool { false }
    func isHotkeyRefused(_ combo: KeyCombo) -> Bool { false }
    func didRecord(_ combo: KeyCombo?) {}
}

final class ShortcutRecorderTests: XCTestCase {
    @MainActor
    func testOnlyTheActiveRecorderRestoresHotkeys() async {
        let coordinator = RecorderCoordinator()
        let first = UUID(), second = UUID()
        coordinator.beginRecording(first)
        coordinator.beginRecording(second)
        coordinator.endRecording(first)
        XCTAssertEqual(coordinator.activeRecorderID, second)
        XCTAssertEqual(coordinator.suspensions, 1)
        XCTAssertEqual(coordinator.restorations, 0)
        coordinator.endRecording(second)
        coordinator.endRecording(second)
        XCTAssertNil(coordinator.activeRecorderID)
        XCTAssertEqual(coordinator.restorations, 1)
    }

    @MainActor
    func testSpecialKeysAndUnknownLegacyCode() async {
        XCTAssertEqual(KeyboardLayout.name(for: 0x7A), "F1")
        XCTAssertNil(KeyboardLayout.name(for: .max))
        XCTAssertEqual(KeyboardLayout.modifiers(from: [.capsLock, .function, .option, .control]), [.control, .option])
    }
}
#endif
