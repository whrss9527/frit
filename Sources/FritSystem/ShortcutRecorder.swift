#if os(macOS)
import AppKit
import Combine
import FritCore
import SwiftUI

/// 同一 App 的所有录入器共用一个协调器。activeRecorderID 变化时需发布更新。
@MainActor
public protocol ShortcutRecording: ObservableObject {
    var activeRecorderID: UUID? { get set }
    var osMajorVersion: Int { get }
    func suspendHotkeys()
    func restoreHotkeys()
    func isHotkeyInConflict(_ combo: KeyCombo) -> Bool
    func isHotkeyRefused(_ combo: KeyCombo) -> Bool
    func didRecord(_ combo: KeyCombo?)
}

extension ShortcutRecording {
    /// 快速切换两个录入器时只暂停一次。旧监听器停止时不能恢复新会话的快捷键。
    func beginRecording(_ id: UUID) {
        if activeRecorderID == nil { suspendHotkeys() }
        activeRecorderID = id
    }

    func endRecording(_ id: UUID) {
        guard activeRecorderID == id else { return }
        activeRecorderID = nil
        restoreHotkeys()
    }
}

/// 键位要求由 App 决定，辅助功能名称可带上用途。
@MainActor
public struct ShortcutRecorder<Coordinator: ShortcutRecording>: View {
    @Binding private var combo: KeyCombo?
    public var minimum: ModifierRequirement
    public var purpose: String?
    @ObservedObject private var coordinator: Coordinator

    @State private var id = UUID()
    @State private var recordingWindow: ShortcutWindow<NSWindow>?
    private var isRecording: Bool { recordingWindow != nil }
    @State private var monitor: Any?
    @State private var problem: KeyCombo.Problem?

    public init(
        combo: Binding<KeyCombo?>,
        minimum: ModifierRequirement = .commandOptionOrControl,
        purpose: String? = nil,
        coordinator: Coordinator
    ) {
        self._combo = combo
        self.minimum = minimum
        self.purpose = purpose
        self.coordinator = coordinator
    }

    public var body: some View {
        HStack(spacing: 6) {
            Button {
                isRecording ? stop() : start()
            } label: {
                Text(verbatim: label)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .frame(minWidth: 120)
                    .foregroundStyle(labelColor)
            }
            .buttonStyle(.borderedProminent)
            .tint(isRecording ? Color.accentColor : Color.secondary)
            .help(helpText)
            .accessibilityLabel(purpose.map { Text("Shortcut for \($0)") } ?? Text("Shortcut"))
            .accessibilityValue(Text(verbatim: label))

            if combo != nil, !isRecording {
                Button {
                    combo = nil
                    coordinator.didRecord(nil)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: prompt("Remove shortcut")))
                .accessibilityLabel(Text(verbatim: prompt("Remove shortcut")))
            }
        }
        .onDisappear(perform: stop)
        .onChange(of: coordinator.activeRecorderID) { _ in
            if isRecording, coordinator.activeRecorderID != id {
                stop()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.willCloseNotification))) { note in
            if recordingWindow?.matches(note.object as? NSWindow) == true { stop() }
        }
    }

    // 录入器跟随宿主的本地化资源，允许 App 覆盖界面语言。
    private func prompt(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: FritLocalization.overriddenBundle(in: .main) ?? .main)
    }

    private var label: String {
        if isRecording {
            switch problem {
            case .needsModifier:
                return minimum == .any ? prompt("Add a modifier key") : prompt("Add ⌘, ⌥ or ⌃")
            case .needsCommandOrControl:
                return prompt("Add ⌘ or ⌃")
            case nil:
                return prompt("Type a shortcut…")
            }
        }
        if let combo {
            return KeyboardLayout.displayString(for: combo)
        }
        return prompt("Record Shortcut")
    }

    private var labelColor: Color {
        if problem != nil { return .red }
        if isRefused || isUsedTwice { return .orange }
        return .primary
    }

    private var helpText: Text {
        if isRefused {
            return Text(verbatim: prompt("macOS did not accept this shortcut. Another app may already use it."))
        }
        if isUsedTwice {
            return Text(verbatim: prompt("This shortcut is assigned more than once. Only one copy will work."))
        }
        return Text(verbatim: "")
    }

    private var isUsedTwice: Bool {
        guard let combo, !isRecording else { return false }
        return coordinator.isHotkeyInConflict(combo)
    }

    private var isRefused: Bool {
        guard let combo, !isRecording else { return false }
        return coordinator.isHotkeyRefused(combo)
    }

    private func start() {
        guard !isRecording, let window = NSApp.keyWindow else { return }
        coordinator.beginRecording(id)
        recordingWindow = ShortcutWindow(window)
        problem = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                // onChange 尚未移除旧监听器时，把事件交还给当前录入器。
                guard let recordingWindow, coordinator.activeRecorderID == id else { return event }
                guard recordingWindow.accepts(eventWindow: event.window, keyWindow: NSApp.keyWindow) else {
                    stop()
                    return event
                }
                if !event.isARepeat { handle(event) }
                return nil
            }
        }
        if monitor == nil { stop() }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard isRecording else { return }
        recordingWindow = nil
        problem = nil
        coordinator.endRecording(id)
    }

    private func handle(_ event: NSEvent) {
        let candidate = KeyCombo(keyCode: UInt32(event.keyCode), modifiers: KeyboardLayout.modifiers(from: event.modifierFlags))
        switch ShortcutInput(candidate, osMajorVersion: coordinator.osMajorVersion, minimum: minimum) {
        case .cancel:
            break
        case .clear:
            combo = nil
            coordinator.didRecord(nil)
        case .reject(let problem):
            self.problem = problem
            NSSound.beep()
            return
        case .record(let value):
            combo = value
            coordinator.didRecord(value)
        }
        stop()
    }
}
#endif
