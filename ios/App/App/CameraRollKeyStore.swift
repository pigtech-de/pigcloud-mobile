#if PIGCLOUD_CAMERA_ROLL
import Foundation
import Security
import CryptoKit

struct CameraRollEnrolled {
    let material: String
    let apiKey: String
    let apiKeyId: String
    let endpoint: String
    let account: String
    let keyEpoch: Int
}

struct CameraRollRetired {
    let id: String
    let endpoint: String
    let apiKey: String
    let apiKeyId: String
    let rejected: Int
    let pending: Bool
}

enum CameraRollKeyStoreError: Error {
    case encodeFailed
    case writeFailed(OSStatus)
    case unreadable(OSStatus)
}

enum CameraRollKeySwap {
    private static let swap = NSRecursiveLock()
    private static let flag = NSLock()
    private static var open: AnyObject?

    static func locked<T>(_ work: () throws -> T) rethrows -> T {
        swap.lock()
        defer { swap.unlock() }
        return try work()
    }

    static func opened(_ enrolment: AnyObject) {
        flag.lock()
        open = enrolment
        flag.unlock()
    }

    static func closed(_ enrolment: AnyObject) {
        flag.lock()
        if open === enrolment {
            open = nil
        }
        flag.unlock()
    }

    static var enrolmentOpen: Bool {
        flag.lock()
        defer { flag.unlock() }
        return open != nil
    }
}

struct CameraRollKeyStore {
    static let payloadVersion = 1
    private static let service = "de.pigcloud.app.cameraroll.v1"
    private static let retiredService = "de.pigcloud.app.cameraroll.retired.v1"
    private static let storedFields: Set<String> = ["v", "endpoint", "account", "key_epoch", "material", "api_key", "api_key_id"]
    private static let retiredFields: Set<String> = ["v", "endpoint", "api_key", "api_key_id", "rejected", "pending"]

    static func scope(endpoint: String, account: String) -> String {
        let digest = SHA256.hash(data: Data((endpoint + "|" + account).utf8))
        return Array(digest).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func isEnrolled(_ scope: String) -> Bool {
        let status = presence(CameraRollKeyStore.service, scope)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    func missing(_ scope: String) -> Bool {
        return presence(CameraRollKeyStore.service, scope) == errSecItemNotFound
    }

    func store(scope: String, endpoint: String, account: String, keyEpoch: Int, material: String, apiKey: String, apiKeyId: String) throws {
        let record: [String: Any] = [
            "v": CameraRollKeyStore.payloadVersion,
            "endpoint": endpoint,
            "account": account,
            "key_epoch": keyEpoch,
            "material": material,
            "api_key": apiKey,
            "api_key_id": apiKeyId
        ]
        guard Set(record.keys) == CameraRollKeyStore.storedFields,
              let data = try? JSONSerialization.data(withJSONObject: record) else {
            throw CameraRollKeyStoreError.encodeFailed
        }
        try write(CameraRollKeyStore.service, scope, data)
    }

    func load(_ scope: String) throws -> CameraRollEnrolled? {
        guard let data = try read(CameraRollKeyStore.service, scope) else {
            return nil
        }
        guard let record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (record["v"] as? NSNumber)?.intValue == CameraRollKeyStore.payloadVersion else {
            clear(scope)
            return nil
        }
        let endpoint = record["endpoint"] as? String ?? ""
        let account = record["account"] as? String ?? ""
        guard CameraRollKeyStore.scope(endpoint: endpoint, account: account) == scope else {
            clear(scope)
            return nil
        }
        return CameraRollEnrolled(
            material: record["material"] as? String ?? "",
            apiKey: record["api_key"] as? String ?? "",
            apiKeyId: record["api_key_id"] as? String ?? "",
            endpoint: endpoint,
            account: account,
            keyEpoch: (record["key_epoch"] as? NSNumber)?.intValue ?? 0
        )
    }

    func clear(_ scope: String) {
        delete(CameraRollKeyStore.service, scope)
    }

    func scopes() -> [String] {
        return names(CameraRollKeyStore.service)
    }

    func retire(_ scope: String) throws {
        if let old = try load(scope) {
            try setAside(old, pending: false)
        }
        clear(scope)
    }

    @discardableResult
    func setAside(_ old: CameraRollEnrolled, pending: Bool) throws -> String? {
        guard !old.apiKey.isEmpty, !old.apiKeyId.isEmpty else { return nil }
        let id = CameraRollKeyStore.scope(endpoint: old.endpoint, account: old.apiKeyId)
        try writeRetired(id: id, endpoint: old.endpoint, apiKey: old.apiKey, apiKeyId: old.apiKeyId, rejected: 0, pending: pending)
        return id
    }

    func settlePending(liveKeyId: String) {
        for item in retired() where item.pending {
            if item.apiKeyId == liveKeyId {
                dropRetired(item.id)
            } else {
                try? writeRetired(id: item.id, endpoint: item.endpoint, apiKey: item.apiKey, apiKeyId: item.apiKeyId, rejected: item.rejected, pending: false)
            }
        }
    }

    func retired() -> [CameraRollRetired] {
        var out: [CameraRollRetired] = []
        for id in names(CameraRollKeyStore.retiredService) {
            let data: Data?
            do {
                data = try read(CameraRollKeyStore.retiredService, id)
            } catch {
                continue
            }
            guard let found = data else { continue }
            guard let entry = (try? JSONSerialization.jsonObject(with: found)) as? [String: Any],
                  (entry["v"] as? NSNumber)?.intValue == CameraRollKeyStore.payloadVersion,
                  let endpoint = entry["endpoint"] as? String,
                  let apiKey = entry["api_key"] as? String, !apiKey.isEmpty,
                  let apiKeyId = entry["api_key_id"] as? String, !apiKeyId.isEmpty else {
                dropRetired(id)
                continue
            }
            out.append(CameraRollRetired(
                id: id,
                endpoint: endpoint,
                apiKey: apiKey,
                apiKeyId: apiKeyId,
                rejected: (entry["rejected"] as? NSNumber)?.intValue ?? 0,
                pending: (entry["pending"] as? Bool) ?? false
            ))
        }
        return out
    }

    func noteRejected(_ item: CameraRollRetired) {
        let seen = item.rejected + 1
        if seen >= CameraRollPolicy.retiredRejectedLimit {
            dropRetired(item.id)
            return
        }
        try? writeRetired(id: item.id, endpoint: item.endpoint, apiKey: item.apiKey, apiKeyId: item.apiKeyId, rejected: seen, pending: item.pending)
    }

    func hasRetired() -> Bool {
        return !names(CameraRollKeyStore.retiredService).isEmpty
    }

    func dropRetired(_ id: String) {
        delete(CameraRollKeyStore.retiredService, id)
    }

    private func writeRetired(id: String, endpoint: String, apiKey: String, apiKeyId: String, rejected: Int, pending: Bool) throws {
        let entry: [String: Any] = [
            "v": CameraRollKeyStore.payloadVersion,
            "endpoint": endpoint,
            "api_key": apiKey,
            "api_key_id": apiKeyId,
            "rejected": rejected,
            "pending": pending
        ]
        guard Set(entry.keys) == CameraRollKeyStore.retiredFields,
              let data = try? JSONSerialization.data(withJSONObject: entry) else {
            throw CameraRollKeyStoreError.encodeFailed
        }
        try write(CameraRollKeyStore.retiredService, id, data)
    }

    private func presence(_ service: String, _ account: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: false
        ]
        return SecItemCopyMatching(query as CFDictionary, nil)
    }

    private func write(_ service: String, _ account: String, _ data: Data) throws {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        var add = match
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let changes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            status = SecItemUpdate(match as CFDictionary, changes as CFDictionary)
        }
        guard status == errSecSuccess else {
            throw CameraRollKeyStoreError.writeFailed(status)
        }
    }

    private func read(_ service: String, _ account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw CameraRollKeyStoreError.unreadable(status)
        }
        return data
    }

    private func delete(_ service: String, _ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func names(_ service: String) -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let found = items as? [[String: Any]] else {
            return []
        }
        return found.compactMap { $0[kSecAttrAccount as String] as? String }
    }
}
#endif
