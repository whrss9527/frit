#if os(macOS)
import Foundation
import UserNotifications
import XCTest
@testable import FritSystem

final class ApplicationServicesTests: XCTestCase {
    func testLoginAndNotificationAvailabilityRequiresAnApplicationBundle() {
        XCTAssertEqual(LoginItem.isAvailable, ApplicationBundle.isAvailable(url: Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier))
        let app = URL(fileURLWithPath: "/Applications/Sample.app")
        XCTAssertTrue(ApplicationBundle.isAvailable(url: app, identifier: "example.Sample"))
        XCTAssertFalse(ApplicationBundle.isAvailable(url: app, identifier: nil))
        XCTAssertFalse(ApplicationBundle.isAvailable(url: app, identifier: ""))
        XCTAssertFalse(ApplicationBundle.isAvailable(url: URL(fileURLWithPath: "/bin/sample"), identifier: "example.Sample"))
    }

    @MainActor
    func testPermissionTransitionsAndRelaunch() async {
        let key = "FritTests." + UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let center = PermissionCenter(accessibility: false, screenRecording: false, accessibilityWasGrantedKey: key)
        var grants = 0
        center.onAccessibilityGranted = { grants += 1 }
        XCTAssertFalse(center.needsAccessibilityAgain)
        XCTAssertEqual(center.pollInterval, .seconds(1))
        center.update(trusted: true, capture: true)
        center.update(trusted: true, capture: true)
        XCTAssertEqual(grants, 1)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: key))
        XCTAssertEqual(center.pollInterval, .seconds(10))
        XCTAssertTrue(center.needsRelaunch)
        XCTAssertFalse(center.canCapture)
        center.update(trusted: false, capture: false)
        XCTAssertTrue(center.needsAccessibilityAgain)
        XCTAssertFalse(center.needsRelaunch)
        let relaunched = PermissionCenter(accessibility: false, screenRecording: true, accessibilityWasGrantedKey: key)
        XCTAssertTrue(relaunched.needsAccessibilityAgain)
        XCTAssertTrue(relaunched.canCapture)
    }

    @MainActor
    func testMonitoringCanRestartAndDoesNotRetainTheCenter() async {
        weak var reference: PermissionCenter?
        do {
            let center = PermissionCenter(accessibility: false, screenRecording: false, accessibilityWasGranted: false)
            reference = center
            center.startMonitoring()
            center.startMonitoring()
            center.stopMonitoring()
            center.startMonitoring()
        }
        XCTAssertNil(reference)
    }

    @MainActor
    func testSandboxSkipsReset() async {
        let center = PermissionCenter(accessibility: false, screenRecording: false, isSandboxed: true)
        let reset = await center.resetAccessibility()
        XCTAssertFalse(reset)
    }

    @MainActor
    func testNotificationIdentifierCategoryAndRouting() async {
        // 不调用真实的通知中心，不请求测试机权限。
        let notifier = Notifier(categories: [], bundleIdentifier: nil)
        let request = Notifier.makeRequest(title: "更新", body: "发现新版本", route: "about",
                                           category: "update", identifier: "release")
        XCTAssertEqual(request.identifier, "release")
        XCTAssertEqual(request.content.categoryIdentifier, "update")
        XCTAssertEqual(request.content.userInfo["route"] as? String, "about")
        var events = [String]()
        notifier.onOpen = { route in events.append(route ?? "default") }
        notifier.onAction = { action, route in events.append(action + "/" + (route ?? "")) }
        notifier.handle(action: UNNotificationDefaultActionIdentifier, route: nil)
        notifier.handle(action: UNNotificationDismissActionIdentifier, route: "about")
        notifier.handle(action: "install", route: "about")
        XCTAssertEqual(events, ["default", "install/about"])
    }
}
#endif
