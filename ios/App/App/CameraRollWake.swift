#if PIGCLOUD_CAMERA_ROLL
import Foundation
import Pigcloud

enum CameraRollFailure: Error {
    case binding
    case badJSON
}

enum CameraRollPrefs {
    static let defaults = UserDefaults.standard
    static let uploadEnabled = "pigcloud.cameraRoll.uploadEnabled"
    static let endpoint = "pigcloud.cameraRoll.endpoint"
    static let account = "pigcloud.cameraRoll.account"
    static let apiKeyId = "pigcloud.cameraRoll.apiKeyId"
    static let keyEpoch = "pigcloud.cameraRoll.keyEpoch"
    static let state = "pigcloud.cameraRoll.state"
    static let pauseReason = "pigcloud.cameraRoll.pauseReason"
    static let revocationStrikeAt = "pigcloud.cameraRoll.revocationStrikeAt"
    static let attempts = "pigcloud.cameraRoll.wakeAttempts"
    static let lastCheckAt = "pigcloud.cameraRoll.lastCheckAt"
    static let requiresCharging = "pigcloud.cameraRoll.requiresCharging"
    static let signedOut = "pigcloud.cameraRoll.signedOut"

    static func uploadsAllowed() -> Bool {
        return bool(uploadEnabled) && !bool(signedOut)
    }

    static func string(_ key: String) -> String {
        return defaults.string(forKey: key) ?? ""
    }

    static func int(_ key: String) -> Int {
        return defaults.integer(forKey: key)
    }

    static func bool(_ key: String) -> Bool {
        return defaults.bool(forKey: key)
    }

    static func nowMillis() -> Int {
        return Int(Date().timeIntervalSince1970 * 1000)
    }
}

enum CameraRollState {
    static let idle = "idle"
    static let paused = "paused"
    static let reenrolNeeded = "reenrolNeeded"
    static let notEnrolled = "notEnrolled"
    static let signedOut = "signedOut"
}

enum CameraRollJSON {
    static func string(_ value: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw CameraRollFailure.badJSON
        }
        return text
    }

    static func object(_ text: String) throws -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CameraRollFailure.badJSON
        }
        return value
    }
}

enum CameraRollPaths {
    static func configDir() throws -> String {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return base.appendingPathComponent("pigcloud", isDirectory: true).path
    }

    static func cacheDir() throws -> String {
        let base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return base.appendingPathComponent("pigcloud-upload", isDirectory: true).path
    }
}

final class CameraRollSessionGate {
    static let shared = CameraRollSessionGate()
    static let ownerWake = "wake"
    static let ownerUpload = "upload"

    private let lock = NSLock()
    private var owner: String?
    private var wakeDeferred = false

    func acquire(_ who: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let holder = owner {
            if who == CameraRollSessionGate.ownerWake {
                wakeDeferred = true
            }
            return holder
        }
        owner = who
        return nil
    }

    func release(_ who: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if owner == who {
            owner = nil
        }
        let owed = wakeDeferred && who != CameraRollSessionGate.ownerWake
        if owed {
            wakeDeferred = false
        }
        return owed
    }
}

enum CameraRollRevoker {
    private static let busy = NSLock()

    static func revokeRetired() {
        guard busy.try() else { return }
        defer { busy.unlock() }
        let keys = CameraRollKeyStore()
        for item in keys.retired() where !item.pending {
            guard let config = try? CameraRollJSON.string(["endpoint": item.endpoint]) else { continue }
            var error: NSError?
            let answer = MobileRevokeDeviceKey(config, item.apiKey, item.apiKeyId, &error)
            guard error == nil, let result = try? CameraRollJSON.object(answer) else { continue }
            let failure = result["error_class"] as? String ?? ""
            if (result["ok"] as? Bool) == true || failure == "invalid" {
                CameraRollKeySwap.locked { keys.dropRetired(item.id) }
            } else if failure == "unauthorized" || failure == "refused" {
                CameraRollKeySwap.locked { keys.noteRejected(item) }
            }
        }
    }

    static func revokeSoon() {
        DispatchQueue.global(qos: .utility).async {
            revokeRetired()
        }
    }
}

final class CameraRollWake {
    static let shared = CameraRollWake()
    static let baseBackoff: TimeInterval = 30
    static let maxBackoff: TimeInterval = 6 * 60 * 60

    private let keys = CameraRollKeyStore()
    private let queue = DispatchQueue(label: "de.pigcloud.app.cameraroll.wake")
    private var generation = 0

    func schedule(after delay: TimeInterval) {
        queue.async {
            self.generation += 1
            let ticket = self.generation
            self.queue.asyncAfter(deadline: .now() + max(0, delay)) {
                guard ticket == self.generation else { return }
                self.run()
            }
        }
    }

    func cancel() {
        queue.async {
            self.generation += 1
        }
    }

    static func backoff(attempts: Int, retryAfterSeconds: Int) -> TimeInterval {
        let base: TimeInterval
        if retryAfterSeconds > 0 {
            base = min(TimeInterval(retryAfterSeconds), maxBackoff)
        } else {
            let shift = max(0, min(attempts - 1, 20))
            base = min(baseBackoff * pow(2, Double(shift)), maxBackoff)
        }
        let spread = base / 5
        let jitter = Double.random(in: -spread...spread)
        return max(1, base + jitter)
    }

    private func run() {
        if check() == "continue" {
            CameraRollUploader.shared.kick()
        }
    }

    private func check() -> String {
        guard CameraRollPrefs.bool(CameraRollPrefs.uploadEnabled) else { return "" }
        let scope = CameraRollKeyStore.scope(
            endpoint: CameraRollPrefs.string(CameraRollPrefs.endpoint),
            account: CameraRollPrefs.string(CameraRollPrefs.account)
        )
        let strikeAt = CameraRollPrefs.int(CameraRollPrefs.revocationStrikeAt)
        let loaded: CameraRollEnrolled?
        do {
            loaded = try keys.load(scope)
        } catch {
            pause(reason: "store_unreadable", strikeAt: strikeAt, retryAfterSeconds: 0)
            return ""
        }
        guard let enrolled = loaded else { return "" }
        if CameraRollSessionGate.shared.acquire(CameraRollSessionGate.ownerWake) != nil {
            return ""
        }
        defer { _ = CameraRollSessionGate.shared.release(CameraRollSessionGate.ownerWake) }
        do {
            let session = try CameraRollWake.openSession(enrolled)
            defer { session.close() }
            return try verify(enrolled: enrolled, scope: scope, session: session)
        } catch {
            pause(reason: "session_unavailable", strikeAt: strikeAt, retryAfterSeconds: 0)
            return ""
        }
    }

    static func openSession(_ enrolled: CameraRollEnrolled) throws -> MobileSession {
        let config = try CameraRollJSON.string([
            "endpoint": enrolled.endpoint,
            "api_key": enrolled.apiKey,
            "config_dir": CameraRollPaths.configDir(),
            "cache_dir": CameraRollPaths.cacheDir()
        ])
        var error: NSError?
        guard let session = MobileNewSession(config, &error) else {
            if let error = error { throw error }
            throw CameraRollFailure.binding
        }
        do {
            try session.unlockBackground(enrolled.material)
        } catch {
            session.close()
            throw error
        }
        return session
    }

    func verify(enrolled: CameraRollEnrolled, scope: String, session: MobileSession) throws -> String {
        let request = try CameraRollJSON.string([
            "key_epoch": enrolled.keyEpoch,
            "key_identifier": enrolled.apiKeyId,
            "revocation_strike_at": CameraRollPrefs.int(CameraRollPrefs.revocationStrikeAt)
        ])
        var error: NSError?
        let answer = session.checkKeys(request, error: &error)
        if let error = error { throw error }
        let verdict = try CameraRollJSON.object(answer)
        apply(verdict, scope: scope, session: session)
        return verdict["outcome"] as? String ?? "pause"
    }

    private func apply(_ verdict: [String: Any], scope: String, session: MobileSession) {
        let outcome = verdict["outcome"] as? String ?? "pause"
        let reason = verdict["reason"] as? String ?? ""
        let defaults = CameraRollPrefs.defaults
        if outcome == "wipe" {
            CameraRollKeySwap.locked {
                do {
                    try keys.retire(scope)
                } catch {
                    keys.clear(scope)
                }
                CameraRollUploader.dropQueuedWork(session: session)
                defaults.set(false, forKey: CameraRollPrefs.uploadEnabled)
                defaults.removeObject(forKey: CameraRollPrefs.apiKeyId)
                defaults.removeObject(forKey: CameraRollPrefs.keyEpoch)
                defaults.set(CameraRollState.reenrolNeeded, forKey: CameraRollPrefs.state)
                defaults.set(reason, forKey: CameraRollPrefs.pauseReason)
                defaults.set(0, forKey: CameraRollPrefs.revocationStrikeAt)
                defaults.set(0, forKey: CameraRollPrefs.attempts)
                defaults.set(CameraRollPrefs.nowMillis(), forKey: CameraRollPrefs.lastCheckAt)
                defaults.removeObject(forKey: CameraRollPrefs.signedOut)
            }
            CameraRollBackground.schedule()
            cancel()
            CameraRollRevoker.revokeRetired()
            return
        }
        if outcome == "continue" {
            defaults.set(CameraRollState.idle, forKey: CameraRollPrefs.state)
            defaults.set("", forKey: CameraRollPrefs.pauseReason)
            defaults.set(0, forKey: CameraRollPrefs.revocationStrikeAt)
            defaults.set(0, forKey: CameraRollPrefs.attempts)
            defaults.set(CameraRollPrefs.nowMillis(), forKey: CameraRollPrefs.lastCheckAt)
            return
        }
        pause(
            reason: verdict["reason"] as? String ?? "unreachable",
            strikeAt: (verdict["revocation_strike_at"] as? NSNumber)?.intValue ?? 0,
            retryAfterSeconds: (verdict["retry_after_seconds"] as? NSNumber)?.intValue ?? 0
        )
    }

    private func pause(reason: String, strikeAt: Int, retryAfterSeconds: Int) {
        let defaults = CameraRollPrefs.defaults
        let attempts = CameraRollPrefs.int(CameraRollPrefs.attempts) + 1
        defaults.set(CameraRollState.paused, forKey: CameraRollPrefs.state)
        defaults.set(reason, forKey: CameraRollPrefs.pauseReason)
        defaults.set(strikeAt, forKey: CameraRollPrefs.revocationStrikeAt)
        defaults.set(attempts, forKey: CameraRollPrefs.attempts)
        defaults.set(CameraRollPrefs.nowMillis(), forKey: CameraRollPrefs.lastCheckAt)
        schedule(after: CameraRollWake.backoff(attempts: attempts, retryAfterSeconds: retryAfterSeconds))
    }
}
#endif
