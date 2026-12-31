#if os(macOS)
import AppKit
import Carbon.HIToolbox
import FritCore

/// 用 Carbon 注册系统快捷键，不需要辅助功能权限。不同中心使用不同的四字节签名。
@MainActor
public final class HotkeyCenter {
    private struct Registration {
        let combo: KeyCombo
        let ref: EventHotKeyRef
        var action: () -> Void
    }

    private var registrations: [UInt32: Registration] = [:]
    private var handler: EventHandlerRef?
    private let signature: OSType
    private let target = HotkeyTarget()

    public init(signature: OSType) {
        self.signature = signature
        target.center = self
    }

    deinit {
        // 最后一个引用可能从后台释放。Carbon 回调只持有弱引用，清理前不再回调已释放的中心。
        let refs = registrations.values.map(\.ref)
        let handler = handler
        let target = target
        let cleanup = {
            for ref in refs { UnregisterEventHotKey(ref) }
            withExtendedLifetime(target) {
                if let handler { RemoveEventHandler(handler) }
            }
        }
        if Thread.isMainThread { cleanup() }
        else { DispatchQueue.main.async { cleanup() } }
    }

    /// 同一 ID 更新动作或更换组合。新组合被拒绝时保留原来的快捷键。
    @discardableResult
    public func register(_ combo: KeyCombo, id: UInt32? = nil, action: @escaping () -> Void) -> Bool {
        guard install() else { return false }
        var key = id ?? 1
        if id == nil {
            while registrations[key] != nil { key += 1 }
        }
        if registrations[key]?.combo == combo {
            registrations[key]?.action = action
            return true
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode, combo.modifiers.carbonFlags,
            EventHotKeyID(signature: signature, id: key), GetApplicationEventTarget(), 0, &ref
        )
        guard status == OSStatus(noErr), let ref else { return false }
        unregister(id: key)
        registrations[key] = Registration(combo: combo, ref: ref, action: action)
        return true
    }

    public func unregister(id: UInt32) {
        if let entry = registrations.removeValue(forKey: id) { UnregisterEventHotKey(entry.ref) }
    }

    public func unregisterAll() {
        for entry in registrations.values { UnregisterEventHotKey(entry.ref) }
        registrations.removeAll()
    }

    private func install() -> Bool {
        if handler != nil { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        return InstallEventHandler(GetApplicationEventTarget(), hotkeyEventHandler, 1, &spec,
                                   Unmanaged.passUnretained(target).toOpaque(), &handler) == OSStatus(noErr)
    }

    fileprivate func handle(_ key: EventHotKeyID) -> OSStatus {
        guard key.signature == signature, let entry = registrations[key.id] else { return OSStatus(eventNotHandledErr) }
        entry.action()
        return OSStatus(noErr)
    }
}

private final class HotkeyTarget {
    weak var center: HotkeyCenter?
}

private let hotkeyEventHandler: EventHandlerUPP = { _, event, userData in
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var key = EventHotKeyID()
    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
    guard status == OSStatus(noErr) else { return status }
    let target = Unmanaged<HotkeyTarget>.fromOpaque(userData).takeUnretainedValue()
    return MainActor.assumeIsolated {
        target.center?.handle(key) ?? OSStatus(eventNotHandledErr)
    }
}
#endif
