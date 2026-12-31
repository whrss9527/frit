#if os(macOS)
import Foundation
import ServiceManagement

/// 登录项和通知中心都要求进程来自具有标识的应用包。
enum ApplicationBundle {
    static func isAvailable(url: URL, identifier: String?) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "app" && identifier?.isEmpty == false
    }
}

public enum LoginItem {
    public static var isAvailable: Bool {
        ApplicationBundle.isAvailable(url: Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier)
    }

    public static var isEnabled: Bool {
        isAvailable && SMAppService.mainApp.status == .enabled
    }

    /// 已登记但需要用户在「系统设置 → 通用 → 登录项」里批准。
    public static var requiresApproval: Bool {
        isAvailable && SMAppService.mainApp.status == .requiresApproval
    }

    /// 申请登记后仍可能等待批准，调用方应重新读取 requiresApproval。
    public static func set(_ enabled: Bool) throws {
        guard isAvailable else { throw CocoaError(.featureUnsupported) }
        let service = SMAppService.mainApp
        let status = service.status
        if enabled {
            guard status != .enabled, status != .requiresApproval else { return }
            try service.register()
        } else if status == .enabled || status == .requiresApproval {
            try service.unregister()
        }
    }

    /// 改名或移动 App 后重新登记。只应在移动前已开启登录项时调用，旧路径可能已失效。
    @discardableResult
    public static func reregister() -> Bool {
        guard isAvailable else { return false }
        let service = SMAppService.mainApp
        try? service.unregister()
        do {
            try service.register()
            return true
        } catch {
            return false
        }
    }

    public static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
#endif
