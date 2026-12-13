import Foundation
import UIKit
import Capacitor
import LocalAuthentication
import Security

@objc(KeyVaultPlugin)
public class KeyVaultPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "KeyVaultPlugin"
    public let jsName = "KeyVault"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "isAvailable", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "store", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "hasVault", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "unlock", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "bootClock", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "clear", returnType: CAPPluginReturnPromise)
    ]

    private let service = "de.pigcloud.app.applock"
    private let account = "e2ee-private-v1"
    private var locked = true
    private var storeToken: String?

    private func mintStoreToken() -> String {
        var raw = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, raw.count, &raw)
        let token = Data(raw).base64EncodedString()
        storeToken = token
        return token
    }

    private func consumeStoreToken(_ offered: String?) -> Bool {
        guard let expected = storeToken, let offered = offered else { return false }
        guard expected.count == offered.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(expected.utf8, offered.utf8) { diff |= a ^ b }
        if diff == 0 {
            storeToken = nil
            return true
        }
        return false
    }

    override public func load() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(raiseLock),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(raiseLock),
            name: UIScene.didEnterBackgroundNotification,
            object: nil
        )
    }

    @objc private func raiseLock() {
        locked = true
    }

    private let domainStateKey = "de.pigcloud.app.applock.domainState"

    private var promptText: String {
        let german = Locale.preferredLanguages.first?.lowercased().hasPrefix("de") ?? false
        return NSLocalizedString(
            "app_lock_prompt_subtitle",
            tableName: nil,
            bundle: .main,
            value: german ? "Entsperren, um deine Dateien zu öffnen" : "Unlock to reach your files",
            comment: "Face ID prompt shown when the app lock is raised"
        )
    }

    private func biometryDomainState() -> (state: Data?, lockedOut: Bool) {
        let context = LAContext()
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            return (context.evaluatedPolicyDomainState, false)
        }
        return (nil, error?.code == LAError.biometryLockout.rawValue)
    }

    @objc func isAvailable(_ call: CAPPluginCall) {
        let context = LAContext()
        var error: NSError?
        let can = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        call.resolve(["available": can, "strongBox": true, "hasVault": itemExists()])
    }

    @objc func store(_ call: CAPPluginCall) {
        guard let data = call.getString("data"), let bytes = data.data(using: .utf8) else {
            call.reject("bad_input")
            return
        }
        if !consumeStoreToken(call.getString("token")) {
            call.reject("store_not_allowed")
            return
        }
        var acError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            .biometryCurrentSet,
            &acError
        ) else {
            call.reject("unavailable")
            return
        }

        deleteItem()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: bytes,
            kSecAttrAccessControl as String: access
        ]
        if SecItemAdd(query as CFDictionary, nil) == errSecSuccess {
            if let state = biometryDomainState().state {
                UserDefaults.standard.set(state, forKey: domainStateKey)
            } else {
                UserDefaults.standard.removeObject(forKey: domainStateKey)
            }
            call.resolve()
        } else {
            call.reject("store_failed")
        }
    }

    @objc func hasVault(_ call: CAPPluginCall) {
        let present = itemExists()
        var result: [String: Any] = ["present": present, "locked": locked]
        if !present {
            result["storeToken"] = mintStoreToken()
        }
        call.resolve(result)
    }

    @objc func unlock(_ call: CAPPluginCall) {
        guard locked else {
            call.reject("not_locked")
            return
        }
        let current = biometryDomainState()
        if current.lockedOut {
            call.reject("lockout")
            return
        }
        let stored = UserDefaults.standard.data(forKey: domainStateKey)
        if let stored = stored, let state = current.state, stored != state {
            deleteItem()
            call.reject("key_invalidated")
            return
        }
        let context = LAContext()
        context.localizedFallbackTitle = ""
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecUseAuthenticationContext as String: context,
            kSecUseOperationPrompt as String: promptText
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let text = String(data: data, encoding: .utf8) else {
                deleteItem()
                call.reject("key_invalidated")
                return
            }
            locked = false
            if stored == nil, let state = current.state {
                UserDefaults.standard.set(state, forKey: domainStateKey)
            }
            call.resolve(["data": text, "storeToken": mintStoreToken()])
        case errSecItemNotFound:
            call.reject("no_key")
        case errSecUserCanceled:
            call.reject("cancelled")
        case errSecAuthFailed where stored == nil:
            deleteItem()
            call.reject("key_invalidated")
        case errSecAuthFailed, errSecInteractionNotAllowed:
            call.reject("auth_failed")
        default:
            call.reject("unwrap_failed")
        }
    }

    @objc func bootClock(_ call: CAPPluginCall) {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let nanos = mach_continuous_time() / UInt64(timebase.denom) * UInt64(timebase.numer)
        call.resolve(["ms": Double(nanos / 1_000_000)])
    }

    @objc func clear(_ call: CAPPluginCall) {
        deleteItem()
        storeToken = nil
        call.resolve()
    }

    private func itemExists() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: false,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    private func deleteItem() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.removeObject(forKey: domainStateKey)
    }
}
