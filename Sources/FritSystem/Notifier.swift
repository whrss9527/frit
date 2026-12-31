#if os(macOS)
import Foundation
@preconcurrency import UserNotifications

/// 由应用持有一个实例。启动时登记分类和代理，以便重启后仍能接收旧通知的点击。
/// 从命令行运行时不访问要求应用包的系统通知中心。
@MainActor
public final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let center: UNUserNotificationCenter?
    private var authorization: Task<Bool, Never>?

    /// 点击通知正文时返回应用传入的路由，点击自定义按钮时同时返回按钮标识。
    public var onOpen: ((String?) -> Void)?
    public var onAction: ((String, String?) -> Void)?

    public init(categories: [UNNotificationCategory] = [], bundleIdentifier: String? = Bundle.main.bundleIdentifier) {
        let available = ApplicationBundle.isAvailable(url: Bundle.main.bundleURL, identifier: bundleIdentifier)
        center = available ? UNUserNotificationCenter.current() : nil
        super.init()
        center?.delegate = self
        if !categories.isEmpty { registerCategories(categories) }
    }

    public func registerCategories(_ categories: [UNNotificationCategory]) {
        center?.setNotificationCategories(Set(categories))
    }

    /// 并发到达的通知共享一次授权请求。拒绝或请求出错后，允许下次重新检查系统设置。
    public func requestAuthorization() {
        guard let center, authorization == nil else { return }
        authorization = Task { [weak self] in
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) == true
            if !granted { self?.authorization = nil }
            return granted
        }
    }

    /// 同一个 identifier 可更新先前的通知。首次发送会等授权结果，避免提示期间丢失通知。
    public func show(title: String, body: String, route: String? = nil,
                     category: String? = nil, identifier: String = UUID().uuidString) {
        guard let center else { return }
        requestAuthorization()
        guard let authorization else { return }
        let request = Self.makeRequest(title: title, body: body, route: route, category: category, identifier: identifier)
        Task {
            guard await authorization.value else { return }
            try? await center.add(request)
        }
    }

    static func makeRequest(title: String, body: String, route: String?, category: String?, identifier: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let route { content.userInfo = ["route": route] }
        if let category { content.categoryIdentifier = category }
        return UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let route = response.notification.request.content.userInfo["route"] as? String
        await handle(action: response.actionIdentifier, route: route)
    }

    func handle(action: String, route: String?) {
        if action == UNNotificationDefaultActionIdentifier {
            onOpen?(route)
        } else if action != UNNotificationDismissActionIdentifier {
            onAction?(action, route)
        }
    }
}
#endif
