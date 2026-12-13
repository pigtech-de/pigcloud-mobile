#if PIGCLOUD_CAMERA_ROLL
import Foundation
import UIKit
import Network
import Photos
import PhotosUI
import Capacitor
import Pigcloud

@objc(CameraRollPlugin)
public class CameraRollPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "CameraRollPlugin"
    public let jsName = "CameraRoll"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "capabilities", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "status", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "importKnownTags", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "backUpNow", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "signOut", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "signIn", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setRequiresCharging", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestMediaAccess", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setUploadEnabled", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "enrolBegin", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "enrolAwait", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "enrolCancel", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "revoke", returnType: CAPPluginReturnPromise)
    ]

    private static let defaultEnrolTimeoutSeconds = 900
    private static let actionsPath = "/cloud/actions.php"

    private let keys = CameraRollKeyStore()
    private let wake = CameraRollWake.shared
    private let uploader = CameraRollUploader.shared
    private let worker = DispatchQueue(label: "de.pigcloud.app.cameraroll.enrol")
    private let enrolmentLock = NSLock()
    private var enrolment: MobileEnrolment?
    private var enrolmentEndpoint = ""

    override public func load() {
        CameraRollPlugin.forgetRestoredEnrolment()
        worker.async {
            CameraRollPlugin.reconcileStore()
            CameraRollUploader.dropCheckedCloudTags(unchecked: nil)
            CameraRollRevoker.revokeSoon()
        }
        uploader.sweepWhenIdle()
        uploader.setForeground(CameraRollPlugin.onMain { () -> Bool in
            UIDevice.current.isBatteryMonitoringEnabled = true
            return UIApplication.shared.applicationState != .background
        })
        CameraRollConditions.shared.start()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        wakeIfEnabled()
    }

    private func configuredEndpoint() -> String? {
        guard let server = bridge?.config.serverURL,
              let parts = URLComponents(url: server, resolvingAgainstBaseURL: false),
              parts.scheme == "https",
              let host = parts.host, !host.isEmpty else {
            return nil
        }
        var origin = URLComponents()
        origin.scheme = "https"
        origin.host = host
        origin.port = parts.port
        origin.path = CameraRollPlugin.actionsPath
        return origin.string
    }

    private func foreignArgument(_ call: CAPPluginCall, _ name: String, expected: String) -> Bool {
        guard let asked = call.getString(name), !asked.isEmpty else { return false }
        return asked != expected
    }

    @objc private func appWillEnterForeground() {
        uploader.setForeground(true)
        CameraRollRevoker.revokeSoon()
        wakeIfEnabled()
    }

    @objc private func appDidEnterBackground() {
        uploader.setForeground(false)
        CameraRollBackground.schedule()
    }

    @objc func capabilities(_ call: CAPPluginCall) {
        let account = CameraRollPrefs.string(CameraRollPrefs.account)
        call.resolve([
            "cameraRoll": true,
            "platform": "capacitor",
            "os": "ios",
            "host": "capacitor",
            "backgroundKeys": true,
            "biometricGate": false,
            "oneWay": true,
            "wifiOnly": true,
            "chargingOnly": true,
            "queue": true,
            "pairs": false,
            "enrolled": isEnrolled(),
            "account": account,
            "keyEpoch": CameraRollPrefs.int(CameraRollPrefs.keyEpoch),
            "uploadEnabled": CameraRollPrefs.bool(CameraRollPrefs.uploadEnabled)
        ])
    }

    @objc func status(_ call: CAPPluginCall) {
        let enrolled = isEnrolled()
        let uploadEnabled = enrolled && CameraRollPrefs.bool(CameraRollPrefs.uploadEnabled)
        let account = CameraRollPrefs.string(CameraRollPrefs.account)
        let state = CameraRollPlugin.state(
            enrolled: enrolled,
            uploadEnabled: uploadEnabled,
            signedOut: CameraRollPrefs.bool(CameraRollPrefs.signedOut),
            stored: CameraRollPrefs.string(CameraRollPrefs.state)
        )
        if enrolled && account != (call.getString("account") ?? "") {
            call.resolve([
                "enrolled": true,
                "otherAccount": true,
                "uploadEnabled": uploadEnabled,
                "state": state
            ])
            return
        }
        let queue = CameraRollQueue.shared
        let counts = (try? queue.counts()) ?? CameraRollCounts()
        let storedQueueState = CameraRollPrefs.string(CameraRollPrefs.queueState)
        call.resolve([
            "enrolled": enrolled,
            "uploadEnabled": uploadEnabled,
            "account": account,
            "apiKeyId": CameraRollPrefs.string(CameraRollPrefs.apiKeyId),
            "keyEpoch": CameraRollPrefs.int(CameraRollPrefs.keyEpoch),
            "state": state,
            "pauseReason": CameraRollPrefs.string(CameraRollPrefs.pauseReason),
            "lastCheckedAt": CameraRollPrefs.int(CameraRollPrefs.lastCheckAt),
            "counts": ["pending": counts.pending, "uploaded": counts.uploaded, "failed": counts.failed],
            "adopted": CameraRollPrefs.int(CameraRollPrefs.adopted),
            "pendingBytes": (try? queue.pendingBytes()) ?? 0,
            "measuredBytesPerSecond": CameraRollPrefs.int(CameraRollPrefs.measuredRate),
            "uploadsPerHour": CameraRollPolicy.paceUploadsPerHour,
            "rateLimitedUntil": CameraRollPrefs.int(CameraRollPrefs.rateLimitedUntil),
            "queueState": storedQueueState.isEmpty ? CameraRollQueueState.idle : storedQueueState,
            "queueReason": CameraRollPrefs.string(CameraRollPrefs.queueReason),
            "quotaReached": CameraRollPrefs.bool(CameraRollPrefs.quotaStopped),
            "access": CameraRollScanner.access(),
            "network": CameraRollConditions.shared.network(),
            "charging": CameraRollPlugin.charging(),
            "requiresCharging": CameraRollPrefs.bool(CameraRollPrefs.requiresCharging)
        ])
    }

    static func state(enrolled: Bool, uploadEnabled: Bool, signedOut: Bool, stored: String) -> String {
        if !enrolled {
            return stored == CameraRollState.reenrolNeeded ? CameraRollState.reenrolNeeded : CameraRollState.notEnrolled
        }
        if signedOut {
            return CameraRollState.signedOut
        }
        if uploadEnabled && stored == CameraRollState.paused {
            return CameraRollState.paused
        }
        return CameraRollState.idle
    }

    @objc func importKnownTags(_ call: CAPPluginCall) {
        let endpoint = CameraRollPrefs.string(CameraRollPrefs.endpoint)
        let account = CameraRollPrefs.string(CameraRollPrefs.account)
        guard CameraRollPrefs.uploadsAllowed(), isEnrolled(), !account.isEmpty, account == (call.getString("account") ?? "") else {
            call.reject("not_enrolled")
            return
        }
        guard CameraRollPrefs.int(CameraRollPrefs.tagsHoldUntil) > CameraRollPrefs.nowMillis() else {
            call.reject("import_closed")
            return
        }
        let page = call.getArray("tags") ?? []
        guard page.count <= CameraRollPolicy.cloudTagsPageMax else {
            call.reject("page_too_large")
            return
        }
        var tags: [(String, String)] = []
        for entry in page {
            guard let pair = entry as? [String: Any] else {
                call.reject("bad_input")
                return
            }
            let tag = pair["tag"] as? String ?? ""
            let nodeId = pair["nodeId"] as? String ?? ""
            if CameraRollPolicy.isCloudTag(tag, nodeId) {
                tags.append((tag, nodeId))
            }
        }
        let done = call.getBool("done") ?? false
        let scope = CameraRollKeyStore.scope(endpoint: endpoint, account: account)
        worker.async {
            let imported = (try? CameraRollQueue.shared.importTags(scope: scope, tags: tags, maxRows: CameraRollPolicy.cloudTagsMaxRows)) ?? 0
            if done {
                CameraRollPrefs.defaults.removeObject(forKey: CameraRollPrefs.tagsHoldUntil)
                self.uploader.kick()
            }
            call.resolve(["imported": imported])
        }
    }

    @objc func backUpNow(_ call: CAPPluginCall) {
        guard CameraRollPrefs.bool(CameraRollPrefs.uploadEnabled), isEnrolled() else {
            call.reject("not_enrolled")
            return
        }
        if CameraRollPrefs.bool(CameraRollPrefs.signedOut) {
            call.reject("signed_out")
            return
        }
        uploader.backUpNow()
        call.resolve()
    }

    @objc func signOut(_ call: CAPPluginCall) {
        let enrolled = isEnrolled()
        if enrolled {
            CameraRollPrefs.defaults.set(true, forKey: CameraRollPrefs.signedOut)
            wake.cancel()
            uploader.stop()
            CameraRollBackground.schedule()
        }
        call.resolve(["signedOut": enrolled])
    }

    @objc func signIn(_ call: CAPPluginCall) {
        let endpoint = CameraRollPrefs.string(CameraRollPrefs.endpoint)
        let account = CameraRollPrefs.string(CameraRollPrefs.account)
        let configured = configuredEndpoint() ?? ""
        if foreignArgument(call, "endpoint", expected: endpoint.isEmpty ? configured : endpoint) {
            call.reject("bad_endpoint")
            return
        }
        let held = !endpoint.isEmpty && endpoint == configured
        let claimed = call.getString("account") ?? ""
        if held && isEnrolled() && !account.isEmpty && !claimed.isEmpty && claimed != account {
            CameraRollPrefs.defaults.set(true, forKey: CameraRollPrefs.signedOut)
            uploader.stop()
            CameraRollBackground.schedule()
            wake.schedule(after: 0)
            call.resolve(["resumed": false, "paused": true])
            return
        }
        let resumed = held
            && CameraRollPrefs.bool(CameraRollPrefs.signedOut)
            && !account.isEmpty
            && account == claimed
        if resumed {
            CameraRollPrefs.defaults.set(false, forKey: CameraRollPrefs.signedOut)
            wakeIfEnabled()
        }
        call.resolve(["resumed": resumed])
    }

    @objc func setRequiresCharging(_ call: CAPPluginCall) {
        let wanted = call.getBool("enabled") ?? false
        CameraRollPrefs.defaults.set(wanted, forKey: CameraRollPrefs.requiresCharging)
        if CameraRollConditions.shared.met() {
            uploader.kick()
        } else {
            uploader.conditionsLost()
        }
        CameraRollBackground.schedule()
        call.resolve(["requiresCharging": wanted])
    }

    @objc func requestMediaAccess(_ call: CAPPluginCall) {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .limited:
            DispatchQueue.main.async {
                guard let controller = self.bridge?.viewController else {
                    self.finishMediaAccess(call)
                    return
                }
                PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: controller) { _ in
                    self.finishMediaAccess(call)
                }
            }
        case .denied:
            DispatchQueue.main.async {
                if let settings = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(settings)
                }
                self.finishMediaAccess(call)
            }
        default:
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
                self.finishMediaAccess(call)
            }
        }
    }

    private func finishMediaAccess(_ call: CAPPluginCall) {
        let access = CameraRollScanner.access()
        if access != CameraRollPolicy.accessNone && CameraRollPrefs.uploadsAllowed() {
            uploader.kick()
        }
        call.resolve(["access": access])
    }

    @objc func setUploadEnabled(_ call: CAPPluginCall) {
        let wanted = call.getBool("enabled") ?? false
        if wanted && !isEnrolled() {
            call.reject("not_enrolled")
            return
        }
        CameraRollPrefs.defaults.set(wanted, forKey: CameraRollPrefs.uploadEnabled)
        if wanted && CameraRollPrefs.uploadsAllowed() {
            wake.schedule(after: 0)
        } else if !wanted {
            wake.cancel()
            uploader.stop()
            CameraRollBackground.schedule()
        }
        call.resolve(["uploadEnabled": wanted])
    }

    @objc func enrolBegin(_ call: CAPPluginCall) {
        guard let endpoint = configuredEndpoint() else {
            call.reject("bad_endpoint")
            return
        }
        if foreignArgument(call, "endpoint", expected: endpoint) {
            call.reject("bad_endpoint")
            return
        }
        let deviceLabel = call.getString("deviceLabel") ?? ""
        worker.async {
            self.closeEnrolment()
            do {
                let created = try CameraRollPlugin.newEnrolment(endpoint)
                self.setEnrolment(created, endpoint: endpoint)
                var requestError: NSError?
                let answer = created.request(deviceLabel, error: &requestError)
                if let requestError = requestError { throw requestError }
                let request = try CameraRollJSON.object(answer)
                call.resolve([
                    "userCode": request["user_code"] as? String ?? "",
                    "verificationUri": request["verification_uri"] as? String ?? "",
                    "verificationUriComplete": request["verification_uri_complete"] as? String ?? "",
                    "commitment": request["commitment"] as? String ?? "",
                    "interval": (request["interval"] as? NSNumber)?.intValue ?? 0,
                    "expiresIn": (request["expires_in"] as? NSNumber)?.intValue ?? 0
                ])
            } catch {
                self.closeEnrolment()
                call.reject("enrol_failed")
            }
        }
    }

    @objc func enrolAwait(_ call: CAPPluginCall) {
        guard let current = currentEnrolment() else {
            call.reject("no_enrolment")
            return
        }
        let pending = current.enrolment
        let endpoint = current.endpoint
        if foreignArgument(call, "endpoint", expected: endpoint) {
            call.reject("bad_endpoint")
            return
        }
        let claimed = call.getString("account") ?? ""
        guard !claimed.isEmpty else {
            call.reject("account_required")
            return
        }
        let keyEpoch = call.getInt("keyEpoch") ?? 0
        let timeout = call.getInt("timeoutSeconds") ?? CameraRollPlugin.defaultEnrolTimeoutSeconds
        worker.async {
            do {
                var awaitError: NSError?
                let answer = pending.`await`(timeout, error: &awaitError)
                if let awaitError = awaitError { throw awaitError }
                let outcome = try CameraRollJSON.object(answer)
                guard (outcome["ok"] as? Bool) == true else {
                    self.closeEnrolment()
                    call.reject("enrol_refused")
                    return
                }
                let account = outcome["account"] as? String ?? ""
                let username = outcome["username"] as? String ?? ""
                let apiKey = outcome["api_key"] as? String ?? ""
                let apiKeyId = outcome["api_key_id"] as? String ?? ""
                let minted = CameraRollEnrolled(material: "", apiKey: apiKey, apiKeyId: apiKeyId, endpoint: endpoint, account: "", keyEpoch: 0)
                CameraRollKeySwap.locked { _ = try? self.keys.setAside(minted, pending: true) }
                guard !account.isEmpty, !username.isEmpty, account == claimed else {
                    self.abandon(minted, through: pending)
                    self.closeEnrolment()
                    call.reject("account_mismatch")
                    return
                }
                guard self.confirmedByUser(username: username, host: CameraRollPolicy.hostOf(endpoint)) else {
                    self.abandon(minted, through: pending)
                    self.closeEnrolment()
                    call.reject("declined")
                    return
                }
                let sealedEpoch = (outcome["key_epoch"] as? NSNumber)?.intValue ?? keyEpoch
                let scope = CameraRollKeyStore.scope(endpoint: endpoint, account: account)
                let stored: Bool = CameraRollKeySwap.locked {
                    var previous: CameraRollEnrolled?
                    do {
                        previous = try self.keys.load(scope)
                        if let old = previous, old.apiKeyId != apiKeyId {
                            try self.keys.setAside(old, pending: true)
                        }
                        try self.keys.store(
                            scope: scope,
                            endpoint: endpoint,
                            account: account,
                            keyEpoch: sealedEpoch,
                            material: outcome["material"] as? String ?? "",
                            apiKey: apiKey,
                            apiKeyId: apiKeyId
                        )
                    } catch {
                        pending.release(apiKey, keyIdentifier: apiKeyId)
                        self.keys.settlePending(liveKeyId: previous?.apiKeyId ?? "")
                        return false
                    }
                    CameraRollUploader.adoptAccount(scope: scope)
                    let enrolledAt = CameraRollPrefs.nowMillis()
                    let defaults = CameraRollPrefs.defaults
                    defaults.set(endpoint, forKey: CameraRollPrefs.endpoint)
                    defaults.set(account, forKey: CameraRollPrefs.account)
                    defaults.set(apiKeyId, forKey: CameraRollPrefs.apiKeyId)
                    defaults.set(sealedEpoch, forKey: CameraRollPrefs.keyEpoch)
                    defaults.set(true, forKey: CameraRollPrefs.uploadEnabled)
                    defaults.set(CameraRollState.idle, forKey: CameraRollPrefs.state)
                    defaults.set("", forKey: CameraRollPrefs.pauseReason)
                    defaults.set(0, forKey: CameraRollPrefs.revocationStrikeAt)
                    defaults.set(0, forKey: CameraRollPrefs.attempts)
                    defaults.set(false, forKey: CameraRollPrefs.signedOut)
                    defaults.set(enrolledAt + CameraRollPolicy.cloudTagsHoldMillis, forKey: CameraRollPrefs.tagsHoldUntil)
                    defaults.set(enrolledAt / 1000, forKey: CameraRollPrefs.tagsCutoff)
                    self.keys.settlePending(liveKeyId: apiKeyId)
                    self.retireOthers(scope)
                    return true
                }
                self.closeEnrolment()
                CameraRollRevoker.revokeSoon()
                guard stored else {
                    call.reject("enrol_failed")
                    return
                }
                self.wake.schedule(after: 0)
                call.resolve(["enrolled": true, "account": account, "apiKeyId": apiKeyId])
            } catch {
                self.closeEnrolment()
                call.reject("enrol_failed")
            }
        }
    }

    private func abandon(_ minted: CameraRollEnrolled, through pending: MobileEnrolment) {
        let aside = CameraRollKeySwap.locked { try? self.keys.setAside(minted, pending: false) }
        if aside != nil {
            CameraRollRevoker.revokeSoon()
            return
        }
        pending.release(minted.apiKey, keyIdentifier: minted.apiKeyId)
    }

    private func retireOthers(_ scope: String) {
        for replaced in keys.scopes() where replaced != scope {
            try? keys.retire(replaced)
        }
    }

    private func confirmedByUser(username: String, host: String?) -> Bool {
        guard let host = host else { return false }
        let answer = CameraRollConfirmation()
        DispatchQueue.main.async {
            guard let root = self.bridge?.viewController,
                  let scene = root.view.window?.windowScene,
                  UIApplication.shared.applicationState == .active else {
                answer.settle(false)
                return
            }
            var top = root
            while let shown = top.presentedViewController {
                top = shown
            }
            let text = CameraRollConfirmation.texts()
            let alert = UIAlertController(title: text.title, message: String(format: text.message, username, host), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: text.no, style: .cancel) { _ in
                answer.settle(false)
            })
            alert.addAction(UIAlertAction(title: text.yes, style: .default) { _ in
                answer.settle(answer.confirmable())
            })
            answer.watch(alert, scene: scene)
            top.present(alert, animated: true)
        }
        return answer.wait(CameraRollPolicy.confirmWaitSeconds)
    }

    @objc func enrolCancel(_ call: CAPPluginCall) {
        currentEnrolment()?.enrolment.cancel()
        worker.async {
            self.closeEnrolment()
        }
        call.resolve()
    }

    @objc func revoke(_ call: CAPPluginCall) {
        let endpoint = CameraRollPrefs.string(CameraRollPrefs.endpoint)
        let account = CameraRollPrefs.string(CameraRollPrefs.account)
        if foreignArgument(call, "endpoint", expected: endpoint) {
            call.reject("bad_endpoint")
            return
        }
        if foreignArgument(call, "account", expected: account) {
            call.reject("scope_mismatch")
            return
        }
        let scope = CameraRollKeyStore.scope(endpoint: endpoint, account: account)
        guard !endpoint.isEmpty, keys.isEnrolled(scope) else {
            call.reject("not_enrolled")
            return
        }
        wake.cancel()
        uploader.stop()
        let cleared: Bool = CameraRollKeySwap.locked {
            keys.clear(scope)
            guard !keys.isEnrolled(scope) else { return false }
            CameraRollUploader.dropQueuedWork(session: nil)
            let defaults = CameraRollPrefs.defaults
            defaults.set(false, forKey: CameraRollPrefs.uploadEnabled)
            for key in [CameraRollPrefs.apiKeyId, CameraRollPrefs.keyEpoch, CameraRollPrefs.state, CameraRollPrefs.pauseReason, CameraRollPrefs.revocationStrikeAt, CameraRollPrefs.attempts, CameraRollPrefs.signedOut] {
                defaults.removeObject(forKey: key)
            }
            return true
        }
        CameraRollBackground.schedule()
        guard cleared else {
            call.reject("revoke_failed")
            return
        }
        call.resolve(["enrolled": false])
    }

    private func isEnrolled() -> Bool {
        return keys.isEnrolled(CameraRollKeyStore.scope(
            endpoint: CameraRollPrefs.string(CameraRollPrefs.endpoint),
            account: CameraRollPrefs.string(CameraRollPrefs.account)
        ))
    }

    private func wakeIfEnabled() {
        if CameraRollPrefs.uploadsAllowed() && isEnrolled() {
            wake.schedule(after: 0)
        }
    }

    static func reconcileStore() {
        CameraRollKeySwap.locked {
            guard !CameraRollKeySwap.enrolmentOpen else { return }
            let keys = CameraRollKeyStore()
            let defaults = CameraRollPrefs.defaults
            let current = CameraRollKeyStore.scope(
                endpoint: CameraRollPrefs.string(CameraRollPrefs.endpoint),
                account: CameraRollPrefs.string(CameraRollPrefs.account)
            )
            var liveKeyId = ""
            if keys.isEnrolled(current) {
                let live: CameraRollEnrolled?
                do {
                    live = try keys.load(current)
                } catch {
                    return
                }
                if let live = live {
                    liveKeyId = live.apiKeyId
                    if liveKeyId != CameraRollPrefs.string(CameraRollPrefs.apiKeyId) || live.keyEpoch != CameraRollPrefs.int(CameraRollPrefs.keyEpoch) {
                        defaults.set(liveKeyId, forKey: CameraRollPrefs.apiKeyId)
                        defaults.set(live.keyEpoch, forKey: CameraRollPrefs.keyEpoch)
                    }
                }
            }
            keys.settlePending(liveKeyId: liveKeyId)
            for stored in keys.scopes() where stored != current {
                try? keys.retire(stored)
            }
        }
    }

    private static func newEnrolment(_ endpoint: String) throws -> MobileEnrolment {
        let config = try CameraRollJSON.string([
            "endpoint": endpoint,
            "config_dir": CameraRollPaths.configDir()
        ])
        var createError: NSError?
        guard let created = MobileNewEnrolment(config, &createError) else {
            if let createError = createError { throw createError }
            throw CameraRollFailure.binding
        }
        return created
    }

    static func forgetRestoredEnrolment() {
        CameraRollKeySwap.locked {
            guard !CameraRollKeySwap.enrolmentOpen else { return }
            let defaults = CameraRollPrefs.defaults
            let scope = CameraRollKeyStore.scope(
                endpoint: CameraRollPrefs.string(CameraRollPrefs.endpoint),
                account: CameraRollPrefs.string(CameraRollPrefs.account)
            )
            guard !CameraRollPrefs.string(CameraRollPrefs.apiKeyId).isEmpty, CameraRollKeyStore().missing(scope) else { return }
            CameraRollUploader.dropQueuedWork(session: nil)
            defaults.set(false, forKey: CameraRollPrefs.uploadEnabled)
            for key in [CameraRollPrefs.endpoint, CameraRollPrefs.account, CameraRollPrefs.apiKeyId, CameraRollPrefs.keyEpoch, CameraRollPrefs.state, CameraRollPrefs.pauseReason, CameraRollPrefs.revocationStrikeAt, CameraRollPrefs.attempts, CameraRollPrefs.signedOut, CameraRollPrefs.deviceFolder, CameraRollPrefs.queueState, CameraRollPrefs.queueReason, CameraRollPrefs.queueResumeAt, CameraRollPrefs.queueAttempts, CameraRollPrefs.quotaStopped, CameraRollPrefs.quotaCode, CameraRollPrefs.rateLimitedUntil] {
                defaults.removeObject(forKey: key)
            }
        }
    }

    private func currentEnrolment() -> (enrolment: MobileEnrolment, endpoint: String)? {
        enrolmentLock.lock()
        defer { enrolmentLock.unlock() }
        guard let pending = enrolment else { return nil }
        return (pending, enrolmentEndpoint)
    }

    private func setEnrolment(_ value: MobileEnrolment, endpoint: String) {
        enrolmentLock.lock()
        enrolment = value
        enrolmentEndpoint = endpoint
        enrolmentLock.unlock()
        CameraRollKeySwap.opened(value)
    }

    private func closeEnrolment() {
        enrolmentLock.lock()
        let pending = enrolment
        enrolment = nil
        enrolmentEndpoint = ""
        enrolmentLock.unlock()
        if let pending = pending {
            CameraRollKeySwap.closed(pending)
            pending.close()
        }
    }

    static func describe(_ path: NWPath) -> String {
        if path.status != .satisfied {
            return "none"
        }
        return path.isExpensive || path.isConstrained ? "metered" : "unmetered"
    }

    static func charging() -> Bool {
        return onMain {
            let device = UIDevice.current
            device.isBatteryMonitoringEnabled = true
            return device.batteryState == .charging || device.batteryState == .full
        }
    }

    static func onMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }
}

private final class CameraRollConfirmation {
    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var settled = false
    private var yes = false
    private var active = true
    private var observers: [NSObjectProtocol] = []
    private weak var alert: UIAlertController?

    static func texts() -> (title: String, message: String, yes: String, no: String) {
        let german = Locale.preferredLanguages.first?.lowercased().hasPrefix("de") ?? false
        if german {
            return ("Kamerarollen-Backup", "Möchtest du die Fotos dieses Handys im Konto %1$@ auf %2$@ sichern?", "Sichern", "Abbrechen")
        }
        return ("Camera roll backup", "Back up this phone's photos to %1$@ on %2$@?", "Back up", "Cancel")
    }

    func settle(_ value: Bool) {
        lock.lock()
        let first = !settled
        if first {
            settled = true
            yes = value
        }
        lock.unlock()
        if first {
            done.signal()
        }
    }

    func confirmable() -> Bool {
        lock.lock()
        let unobscured = active
        lock.unlock()
        return unobscured && UIApplication.shared.applicationState == .active
    }

    private func setActive(_ value: Bool) {
        lock.lock()
        active = value
        lock.unlock()
    }

    func watch(_ shown: UIAlertController, scene: UIScene) {
        alert = shown
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                self?.settle(false)
            },
            center.addObserver(forName: UIScene.didDisconnectNotification, object: scene, queue: .main) { [weak self] _ in
                self?.settle(false)
            },
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setActive(false)
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                self?.setActive(true)
            }
        ]
    }

    func wait(_ seconds: TimeInterval) -> Bool {
        if done.wait(timeout: .now() + seconds) == .timedOut {
            settle(false)
        }
        DispatchQueue.main.async {
            self.observers.forEach { NotificationCenter.default.removeObserver($0) }
            self.observers = []
            if let shown = self.alert, shown.presentingViewController != nil {
                shown.dismiss(animated: true)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        return yes
    }
}
#endif
