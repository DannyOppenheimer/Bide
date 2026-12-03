import UIKit
import UserNotifications
import BideKit

/// Registers this device for push notifications and turns each one into a
/// refresh, so joins, departures and plan changes on other phones show up at
/// once instead of at the next poll.
///
/// The server sends a push whenever a participant row or a bide's plan
/// changes (backend/push). Every push carries `content-available`, so the app
/// refreshes even when the notification itself is not shown.
@MainActor
final class PushController: NSObject {

    static let shared = PushController()

    /// Brings local state up to date with the server.
    var onChange: (() async -> Void)?

    private var api: (any BideAPI)?

    /// Asks for permission to show notifications and registers with APNs.
    /// Call after each sign-in: the token is registered to the current account.
    func start(api: any BideAPI) {
        self.api = api
        UNUserNotificationCenter.current().delegate = self

        Task {
            let granted = (try? await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])) ?? false
            BideLog.info("push", "Notification permission", ["granted": String(granted)])
            // Registered either way: silent refreshes need no permission.
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    func didRegister(deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        guard let api else { return }
        Task {
            do {
                try await api.registerDevice(apnsToken: token, environment: Self.environment)
                BideLog.info("push", "Device registered", ["environment": Self.environment])
            } catch {
                BideLog.error("push", "Device registration failed", ["error": (error as? APIError)?.logSummary ?? "unknown"])
            }
        }
    }

    func didFailToRegister(_ error: any Error) {
        let nsError = error as NSError
        BideLog.error("push", "APNs registration failed", [
            "domain": nsError.domain,
            "code": String(nsError.code),
        ])
    }

    func handleChange(_ reason: String) async {
        BideLog.info("push", "Refreshing for a push", ["reason": reason])
        await onChange?()
    }

    /// Which APNs server the token belongs to. Builds run from Xcode use the
    /// sandbox; TestFlight and the App Store use production.
    static var environment: String {
        #if DEBUG
        "sandbox"
        #else
        "production"
        #endif
    }
}

extension PushController: UNUserNotificationCenterDelegate {

    /// Shows the banner in the app too, and refreshes behind it.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        await handleChange("foreground")
        return [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await handleChange("opened")
    }
}

/// Receives APNs callbacks, which SwiftUI does not surface.
final class BideAppDelegate: NSObject, UIApplicationDelegate {

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        PushController.shared.didRegister(deviceToken: deviceToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        PushController.shared.didFailToRegister(error)
    }

    /// A push delivered while the app is in the background or not running.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        await PushController.shared.handleChange("background")
        return .newData
    }
}
