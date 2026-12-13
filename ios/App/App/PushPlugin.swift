import Foundation
import UIKit
import UserNotifications
import Capacitor

@objc(PushPlugin)
public class PushPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "PushPlugin"
    public let jsName = "Push"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "register", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pendingRoute", returnType: CAPPluginReturnPromise)
    ]

    private static let eventNotificationOpened = "notificationOpened"
    private static weak var live: PushPlugin?
    private static var launchRoute: String?
    private var waiting: [CAPPluginCall] = []

    override public func load() {
        PushPlugin.live = self
    }

    @objc func pendingRoute(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            let route = PushPlugin.launchRoute
            PushPlugin.launchRoute = nil
            if let route = route {
                call.resolve(["route": route])
            } else {
                call.resolve()
            }
        }
    }

    @objc func register(_ call: CAPPluginCall) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            DispatchQueue.main.async {
                if let error = error {
                    call.reject("Could not ask for notification permission", "permission_failed", error)
                    return
                }
                guard granted else {
                    call.reject("Notifications were denied", "permission_denied")
                    return
                }
                self.waiting.append(call)
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }

    static func registered(_ deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        live?.settle { call in
            call.resolve(["available": true, "token": token, "sandbox": sandbox])
        }
    }

    static func registrationFailed(_ error: Error) {
        live?.settle { call in
            call.reject("Could not get a push token", "token_failed", error)
        }
    }

    static func opened(_ userInfo: [AnyHashable: Any]) {
        guard let route = userInfo["route"] as? String, !route.isEmpty else { return }
        if let plugin = live {
            plugin.notifyListeners(eventNotificationOpened, data: ["route": route], retainUntilConsumed: true)
        } else {
            launchRoute = route
        }
    }

    private func settle(_ finish: (CAPPluginCall) -> Void) {
        let calls = waiting
        waiting.removeAll()
        calls.forEach(finish)
    }

    private static var sandbox: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }
}
