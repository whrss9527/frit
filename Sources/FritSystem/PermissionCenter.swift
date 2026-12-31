#if os(macOS)
import AppKit
@preconcurrency import ApplicationServices
import Combine
import CoreGraphics
import Security

/// 跟踪辅助功能和屏幕录制权限。沙盒版可用 open 和 revealApp 引导用户手动授权。
@MainActor
public final class PermissionCenter: ObservableObject {
    @Published public private(set) var accessibility: Bool
    @Published public private(set) var screenRecording: Bool
    @Published public private(set) var screenRecordingNeedsRelaunch = false
    @Published public private(set) var accessibilityWasGranted: Bool

    private var pollTask: Task<Void, Never>?
    private var activation: AnyCancellable?
    private let grantedAtLaunch: Bool
    private let isSandboxed: Bool
    private let accessibilityWasGrantedKey: String

    /// 仅在辅助功能从未授权变为已授权时调用。
    public var onAccessibilityGranted: (() -> Void)?

    /// 运行期间首次获得屏幕录制权限后，重启程序才能可靠截图。
    public var needsRelaunch: Bool { screenRecordingNeedsRelaunch }
    public var canCapture: Bool { screenRecording && !needsRelaunch }

    /// 以前授权过，但当前构建未获信任，例如更新后系统设置里仍保留旧签名的条目。
    public var needsAccessibilityAgain: Bool { !accessibility && accessibilityWasGranted }

    /// 已有应用可沿用自己的 UserDefaults 键。isSandboxed 也可用于主动禁用提示。
    public init(
        accessibility: Bool? = nil,
        screenRecording: Bool? = nil,
        accessibilityWasGranted: Bool? = nil,
        accessibilityWasGrantedKey: String = "Frit.AccessibilityWasGranted",
        isSandboxed: Bool = false
    ) {
        self.accessibility = accessibility ?? AXIsProcessTrusted()
        let capture = screenRecording ?? CGPreflightScreenCaptureAccess()
        self.screenRecording = capture
        grantedAtLaunch = capture
        self.accessibilityWasGranted = accessibilityWasGranted
            ?? UserDefaults.standard.bool(forKey: accessibilityWasGrantedKey)
        self.isSandboxed = isSandboxed || Self.sandboxEnabled
        self.accessibilityWasGrantedKey = accessibilityWasGrantedKey
    }

    private static var sandboxEnabled: Bool {
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil { return true }
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.security.app-sandbox" as CFString, nil) as? Bool == true
    }

    deinit { pollTask?.cancel() }

    /// 等待授权时快速检查，授权后降低频率，程序回到前台时立即刷新。
    public func startMonitoring() {
        guard pollTask == nil else { return }
        activation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                // 休眠期间不保留中心，否则持有任务的中心无法释放。
                self?.refresh()
                guard let interval = self?.pollInterval else { return }
                do { try await Task.sleep(for: interval, tolerance: .milliseconds(500)) }
                catch { return }
            }
        }
    }

    public func stopMonitoring() {
        pollTask?.cancel()
        pollTask = nil
        activation = nil
    }

    var pollInterval: Duration { accessibility ? .seconds(10) : .seconds(1) }

    public func refresh() {
        update(trusted: AXIsProcessTrusted(), capture: CGPreflightScreenCaptureAccess())
    }

    func update(trusted: Bool, capture: Bool) {
        let newlyTrusted = trusted && !accessibility
        if trusted != accessibility { accessibility = trusted }
        if trusted, !accessibilityWasGranted {
            accessibilityWasGranted = true
            UserDefaults.standard.set(true, forKey: accessibilityWasGrantedKey)
        }
        if capture != screenRecording { screenRecording = capture }
        let relaunch = capture && !grantedAtLaunch
        if relaunch != screenRecordingNeedsRelaunch { screenRecordingNeedsRelaunch = relaunch }
        if newlyTrusted { onAccessibilityGranted?() }
    }

    public func requestAccessibility(promptAllowed: Bool = true) {
        guard promptAllowed, !isSandboxed else { return }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) { open(.accessibility) }
    }

    public func requestScreenRecording(promptAllowed: Bool = true) {
        guard promptAllowed, !isSandboxed else { return }
        if !CGRequestScreenCaptureAccess() { open(.screenRecording) }
    }

    /// 仅重置当前应用的辅助功能记录。重置失败或调用被取消时不继续弹窗。
    @discardableResult
    public func resetAccessibility() async -> Bool {
        guard !isSandboxed, let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty,
              let result = try? await Shell.run("/usr/bin/tccutil", ["reset", "Accessibility", bundleID], timeout: 10),
              result.succeeded else { return false }
        if !Task.isCancelled { requestAccessibility() }
        return true
    }

    /// 在访达中选中程序，用户可把它拖到辅助功能列表。
    public func revealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    public enum Pane {
        case accessibility
        case screenRecording
    }

    public func open(_ pane: Pane) {
        let anchor: String
        switch pane {
        case .accessibility: anchor = "Privacy_Accessibility"
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
#endif
