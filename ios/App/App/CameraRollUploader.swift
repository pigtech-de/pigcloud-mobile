#if PIGCLOUD_CAMERA_ROLL
import Foundation
import UIKit
import Pigcloud

extension CameraRollPrefs {
    static let queueState = "pigcloud.cameraRoll.queueState"
    static let queueReason = "pigcloud.cameraRoll.queueReason"
    static let queueResumeAt = "pigcloud.cameraRoll.queueResumeAt"
    static let queueAttempts = "pigcloud.cameraRoll.queueAttempts"
    static let quotaStopped = "pigcloud.cameraRoll.quotaStopped"
    static let quotaCode = "pigcloud.cameraRoll.quotaCode"
    static let rateLimitedUntil = "pigcloud.cameraRoll.rateLimitedUntil"
    static let paceLastStart = "pigcloud.cameraRoll.paceLastStart"
    static let measuredRate = "pigcloud.cameraRoll.measuredBytesPerSecond"
    static let gaveUpRetryAt = "pigcloud.cameraRoll.gaveUpRetryAt"
    static let deviceFolder = "pigcloud.cameraRoll.deviceFolder"
    static let ensuredFolders = "pigcloud.cameraRoll.ensuredFolders"
    static let tagsHoldUntil = "pigcloud.cameraRoll.cloudTagsHoldUntil"
    static let tagsCutoff = "pigcloud.cameraRoll.cloudTagsCutoff"
    static let adopted = "pigcloud.cameraRoll.adoptedCount"
}

enum CameraRollQueueState {
    static let idle = "idle"
    static let scanning = "scanning"
    static let uploading = "uploading"
    static let paused = "paused"
    static let quotaReached = "quotaReached"
    static let noAccess = "noAccess"
}

final class CameraRollUploader {
    static let shared = CameraRollUploader()
    static let rootFolder = "/Camera roll"
    static let stopRateLimited = "rate_limited"
    static let stagingPrefix = "pigcloud-e2ee-"

    private static let batchDone = "batch_done"
    private static let cancelled = "cancelled"
    private static let lostAccess = "no_access"
    private static let folderGone = "invalid_upload_dir"
    private static let folderRetries = 2
    private static let continueDelay: TimeInterval = 5
    private static let sessionBusyDelay: TimeInterval = 15

    private let queue = DispatchQueue(label: "de.pigcloud.app.cameraroll.upload")
    private let store = CameraRollQueue.shared
    private let keys = CameraRollKeyStore()
    private let lock = NSLock()
    private var foreground = false
    private var background = false
    private var backgroundDone: (() -> Void)?
    private var running = false
    private var rerun = false
    private var stopRequested = false
    private var generation = 0
    private var live: MobileSession?
    private var uploadScope = ""
    private var lastRetryAfterSeconds = 0

    func setForeground(_ on: Bool) {
        lock.lock()
        foreground = on
        if on && running {
            rerun = true
        }
        let stopping = !on && !background
        let session = stopping ? live : nil
        if stopping {
            stopRequested = true
        }
        lock.unlock()
        session?.cancel()
    }

    func kick() {
        lock.lock()
        guard foreground || background, !running else {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()
        queue.async { self.drive() }
    }

    func runInBackground(_ done: @escaping () -> Void) {
        lock.lock()
        background = true
        let replaced = backgroundDone
        backgroundDone = done
        let busy = running
        if busy {
            rerun = true
        } else {
            running = true
        }
        lock.unlock()
        replaced?()
        if !busy {
            queue.async { self.drive() }
        }
    }

    func expire() {
        lock.lock()
        background = false
        if !foreground {
            stopRequested = true
        }
        lock.unlock()
    }

    func cancelExpired() {
        lock.lock()
        let session = foreground || background ? nil : live
        lock.unlock()
        session?.cancel()
    }

    func conditionsLost() {
        lock.lock()
        let session = live
        lock.unlock()
        session?.cancel()
    }

    func sweepWhenIdle() {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        CameraRollExporter.sweep()
    }

    func stop() {
        lock.lock()
        stopRequested = true
        generation += 1
        let session = live
        lock.unlock()
        session?.cancel()
    }

    func backUpNow() {
        let defaults = CameraRollPrefs.defaults
        let quotaCode = CameraRollPrefs.string(CameraRollPrefs.quotaCode)
        if CameraRollPrefs.bool(CameraRollPrefs.quotaStopped) && !quotaCode.isEmpty {
            try? store.retryRefused(quotaCode)
        }
        try? store.retryGaveUp()
        defaults.set(false, forKey: CameraRollPrefs.quotaStopped)
        defaults.set("", forKey: CameraRollPrefs.quotaCode)
        defaults.set(0, forKey: CameraRollPrefs.queueResumeAt)
        defaults.set(0, forKey: CameraRollPrefs.queueAttempts)
        lock.lock()
        generation += 1
        let busy = running
        if busy {
            rerun = true
        }
        lock.unlock()
        if !busy {
            kick()
        }
    }

    static func dropQueuedWork(session: MobileSession?) {
        try? CameraRollQueue.shared.dropCursors()
        try? CameraRollQueue.shared.wipeCloudTags()
        try? CameraRollQueue.shared.resetPasses()
        for key in [CameraRollPrefs.ensuredFolders, CameraRollPrefs.tagsHoldUntil, CameraRollPrefs.tagsCutoff, CameraRollPrefs.adopted, CameraRollPrefs.scanPass, CameraRollPrefs.scanLastFullAt, CameraRollPrefs.scanChangeToken] {
            CameraRollPrefs.defaults.removeObject(forKey: key)
        }
        CameraRollExporter.sweep()
        if let session = session {
            try? session.sweepStaging(nil)
        } else {
            sweepStagingFiles()
        }
    }

    private static func sweepStagingFiles() {
        guard let dir = try? CameraRollPaths.cacheDir(),
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else {
            return
        }
        for name in names where name.hasPrefix(stagingPrefix) {
            try? FileManager.default.removeItem(atPath: (dir as NSString).appendingPathComponent(name))
        }
    }

    static func adoptAccount(scope: String) {
        dropQueuedWork(session: nil)
        try? CameraRollQueue.shared.adoptScope(scope)
    }

    static func dropCheckedCloudTags(unchecked: Int?) {
        let cutoff = CameraRollPrefs.int(CameraRollPrefs.tagsCutoff)
        guard CameraRollPolicy.cloudTagsExpired(cutoffSeconds: cutoff, nowSeconds: CameraRollPrefs.nowMillis() / 1000, unchecked: unchecked ?? -1),
              (try? CameraRollQueue.shared.wipeCloudTags()) != nil else {
            return
        }
        CameraRollPrefs.defaults.removeObject(forKey: CameraRollPrefs.tagsCutoff)
    }

    static func deviceFolder() -> String {
        let stored = CameraRollPrefs.string(CameraRollPrefs.deviceFolder)
        if !stored.isEmpty {
            return stored
        }
        let model = CameraRollScanner.safeName(CameraRollPlugin.onMain { UIDevice.current.model }, kind: CameraRollScanner.kindImage, id: "")
        let folder = rootFolder + "/" + model + " " + String(format: "%04x", UInt32.random(in: 0..<0x10000))
        CameraRollPrefs.defaults.set(folder, forKey: CameraRollPrefs.deviceFolder)
        return folder
    }

    private func continueLater(_ delay: TimeInterval) {
        lock.lock()
        generation += 1
        let ticket = generation
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, delay)) {
            self.lock.lock()
            let current = ticket == self.generation
            self.lock.unlock()
            if current {
                self.kick()
            }
        }
    }

    private func drive() {
        var again = true
        while again {
            let waitForWake = run()
            lock.lock()
            let active = foreground || background
            again = active && (rerun || (waitForWake && background))
            rerun = false
            var done: (() -> Void)?
            if !again {
                running = false
                background = false
                done = backgroundDone
                backgroundDone = nil
            }
            lock.unlock()
            if again && waitForWake {
                Thread.sleep(forTimeInterval: CameraRollUploader.sessionBusyDelay)
            }
            done?()
        }
    }

    private func mayRun() -> Bool {
        lock.lock()
        let allowed = (foreground || background) && !stopRequested
        lock.unlock()
        return allowed && CameraRollPrefs.uploadsAllowed() && CameraRollConditions.shared.met()
    }

    private func setLive(_ session: MobileSession?) {
        lock.lock()
        live = session
        lock.unlock()
    }

    private func run() -> Bool {
        lock.lock()
        stopRequested = false
        lock.unlock()
        CameraRollRevoker.revokeRetired()
        guard CameraRollPrefs.uploadsAllowed() else { return false }
        let holdUntil = CameraRollPrefs.int(CameraRollPrefs.tagsHoldUntil)
        let now = CameraRollPrefs.nowMillis()
        if holdUntil > now {
            continueLater(TimeInterval(holdUntil - now) / 1000)
            return false
        }
        let gate = CameraRollSessionGate.shared
        if let holder = gate.acquire(CameraRollSessionGate.ownerUpload) {
            if holder == CameraRollSessionGate.ownerWake {
                continueLater(CameraRollUploader.sessionBusyDelay)
                return true
            }
            return false
        }
        defer {
            if gate.release(CameraRollSessionGate.ownerUpload) {
                CameraRollWake.shared.schedule(after: 0)
            }
        }
        do {
            try runGated()
        } catch {
            backOff(reason: "session_unavailable", retryAfterSeconds: 0)
        }
        return false
    }

    private func runGated() throws {
        let defaults = CameraRollPrefs.defaults
        lastRetryAfterSeconds = 0
        CameraRollUploader.dropCheckedCloudTags(unchecked: nil)
        try store.requeueInterrupted()
        CameraRollExporter.sweep()
        let started = CameraRollPrefs.nowMillis()
        if CameraRollPolicy.dailyRetryDue(lastRetryAt: CameraRollPrefs.int(CameraRollPrefs.gaveUpRetryAt), now: started) {
            try store.retryGaveUp()
            defaults.set(started, forKey: CameraRollPrefs.gaveUpRetryAt)
        }
        if CameraRollScanner.access() == CameraRollPolicy.accessNone {
            state(CameraRollQueueState.noAccess, "")
            return
        }
        guard mayRun() else { return }

        let scope = CameraRollKeyStore.scope(
            endpoint: CameraRollPrefs.string(CameraRollPrefs.endpoint),
            account: CameraRollPrefs.string(CameraRollPrefs.account)
        )
        let loaded: CameraRollEnrolled?
        do {
            loaded = try keys.load(scope)
        } catch {
            CameraRollWake.shared.schedule(after: 0)
            return
        }
        guard let enrolled = loaded else { return }
        uploadScope = scope

        let session = try CameraRollWake.openSession(enrolled)
        setLive(session)
        defer {
            setLive(nil)
            session.close()
        }
        let held = try CameraRollUploader.jsonArray(store.heldCursors())
        try session.sweepStagingExcept(held, removed: nil)

        var first = true
        while true {
            guard try verifyContinues(enrolled, scope: scope, session: session) else { return }
            if first {
                first = false
                state(CameraRollQueueState.scanning, "")
                if try CameraRollScanner.scan(store) == CameraRollPolicy.accessNone {
                    state(CameraRollQueueState.noAccess, "")
                    return
                }
                if CameraRollPrefs.bool(CameraRollPrefs.quotaStopped) {
                    state(CameraRollQueueState.quotaReached, CameraRollPrefs.string(CameraRollPrefs.quotaCode))
                    return
                }
                let now = CameraRollPrefs.nowMillis()
                let rateLimitedUntil = CameraRollPrefs.int(CameraRollPrefs.rateLimitedUntil)
                if rateLimitedUntil > now {
                    state(CameraRollQueueState.paused, CameraRollUploader.stopRateLimited)
                    continueLater(TimeInterval(rateLimitedUntil - now) / 1000)
                    return
                }
                if CameraRollPrefs.int(CameraRollPrefs.queueResumeAt) > now {
                    return
                }
                state(CameraRollQueueState.uploading, "")
            }
            let stop = try drain(session)
            if stop != CameraRollUploader.batchDone || !mayRun() {
                CameraRollUploader.dropCheckedCloudTags(unchecked: try? store.unsettled())
                settle(stop)
                return
            }
        }
    }

    private func verifyContinues(_ enrolled: CameraRollEnrolled, scope: String, session: MobileSession) throws -> Bool {
        return try CameraRollWake.shared.verify(enrolled: enrolled, scope: scope, session: session) == "continue"
    }

    private func drain(_ session: MobileSession) throws -> String {
        let deadline = CameraRollPrefs.nowMillis() + CameraRollPolicy.batchMillis
        let folder = CameraRollUploader.deviceFolder()
        while mayRun() {
            let now = CameraRollPrefs.nowMillis()
            if now >= deadline {
                return CameraRollUploader.batchDone
            }
            let wait = CameraRollPolicy.paceDelay(lastStart: CameraRollPrefs.int(CameraRollPrefs.paceLastStart), now: now)
            if wait > 0 {
                Thread.sleep(forTimeInterval: TimeInterval(wait) / 1000)
                continue
            }
            guard let asset = try store.nextPending(now: now) else {
                return ""
            }
            CameraRollPrefs.defaults.set(now, forKey: CameraRollPrefs.paceLastStart)
            try store.transition(asset.platformId, CameraRollPolicy.evUploadStart)
            if let stop = try uploadOne(session, asset, folder: folder) {
                return stop
            }
        }
        return CameraRollUploader.cancelled
    }

    private func uploadOne(_ session: MobileSession, _ asset: CameraRollAsset, folder: String) throws -> String? {
        guard let source = CameraRollScanner.resolve(asset) else {
            if CameraRollScanner.access() == CameraRollPolicy.accessNone {
                try store.transition(asset.platformId, CameraRollPolicy.evUploadRetry)
                return CameraRollUploader.lostAccess
            }
            try store.transition(asset.platformId, CameraRollPolicy.evUnreadable)
            return nil
        }
        let export: CameraRollExport
        do {
            export = try CameraRollExporter.export(source.resource, platformId: asset.platformId, shouldStop: { !self.mayRun() })
        } catch CameraRollExportError.cancelled {
            try store.transition(asset.platformId, CameraRollPolicy.evUploadRetry)
            return CameraRollUploader.cancelled
        } catch CameraRollExportError.photos {
            try strike(session, asset, code: CameraRollPolicy.photosUnavailable, cursor: nil)
            return CameraRollPolicy.photosUnavailable
        } catch {
            try strike(session, asset, code: CameraRollPolicy.ioError, cursor: nil)
            return nil
        }
        defer { CameraRollExporter.remove(export.url) }

        try store.update(asset.platformId, [("content_hash", .text(export.sha256)), ("size", .int(export.size)), ("display_name", .text(source.scanned.displayName))])
        if let twin = try store.uploadedWithHash(export.sha256, except: asset.platformId, scope: uploadScope) {
            try store.transition(asset.platformId, CameraRollPolicy.evDuplicate, [("node_id", .text(twin.nodeId ?? "")), ("uploaded_scope", .text(uploadScope)), ("chunk_cursor", .null)])
            return nil
        }
        if asset.contentHash == export.sha256 && asset.nodeId != nil && asset.uploadedScope == uploadScope {
            try store.transition(asset.platformId, CameraRollPolicy.evDuplicate, [("chunk_cursor", .null)])
            return nil
        }
        if let node = adoptedNode(session, asset, created: source.created, sha256: export.sha256) {
            try store.transition(asset.platformId, CameraRollPolicy.evDuplicate, [("node_id", .text(node)), ("uploaded_scope", .text(uploadScope)), ("chunk_cursor", .null)])
            CameraRollPrefs.defaults.set(CameraRollPrefs.int(CameraRollPrefs.adopted) + 1, forKey: CameraRollPrefs.adopted)
            return nil
        }

        let remoteDir = asset.relativeDir.isEmpty ? folder : folder + "/" + asset.relativeDir
        if let stop = try ensureFolder(session, asset, remoteDir) {
            return stop
        }
        let fileName = try remoteName(asset, displayName: source.scanned.displayName, remoteDir: remoteDir)
        try store.update(asset.platformId, [("remote_path", .text(remoteDir + "/" + fileName))])

        var request: [String: Any] = ["local_path": export.url.path, "remote_dir": remoteDir, "file_name": fileName]
        if let cursor = asset.chunkCursor {
            request["cursor"] = cursor
        }
        guard mayRun() else {
            try store.transition(asset.platformId, CameraRollPolicy.evUploadRetry)
            return CameraRollUploader.cancelled
        }
        let started = Date()
        var error: NSError?
        let answer = session.upload(try CameraRollJSON.string(request), sink: nil, error: &error)
        if let error = error {
            throw error
        }
        let result = try CameraRollJSON.object(answer)
        if (result["ok"] as? Bool) == true && asset.chunkCursor == nil {
            let rate = CameraRollPolicy.blendRate(
                previous: CameraRollPrefs.int(CameraRollPrefs.measuredRate),
                bytes: export.size,
                millis: Int(Date().timeIntervalSince(started) * 1000)
            )
            CameraRollPrefs.defaults.set(rate, forKey: CameraRollPrefs.measuredRate)
        }
        return try applyResult(session, asset, result)
    }

    private func adoptedNode(_ session: MobileSession, _ asset: CameraRollAsset, created: Int, sha256: String) -> String? {
        guard CameraRollPolicy.adoptable(createdSeconds: created, cutoffSeconds: CameraRollPrefs.int(CameraRollPrefs.tagsCutoff), firstPass: asset.firstPass),
              (try? store.hasCloudTags(uploadScope)) == true else {
            return nil
        }
        var error: NSError?
        let tag = session.contentTag(sha256, error: &error)
        guard error == nil, let node = try? store.cloudNode(uploadScope, tag: tag) else {
            return nil
        }
        return node
    }

    private func remoteName(_ asset: CameraRollAsset, displayName: String, remoteDir: String) throws -> String {
        let siblings = try store.siblings(of: asset)
        let fallback = CameraRollScanner.fallbackName(asset.kind, id: asset.localIdentifier)
        if let paired = siblings.compactMap({ $0.remotePath }).first(where: { $0.hasPrefix(remoteDir + "/") }) {
            let pairedName = String(paired.dropFirst(remoteDir.count + 1))
            return CameraRollScanner.cleanName(CameraRollScanner.stem(pairedName) + CameraRollScanner.extensionPart(displayName), fallback: fallback)
        }
        for name in [displayName] + siblings.map({ $0.displayName }) {
            if try store.remotePathTaken(remoteDir + "/" + name, exceptAsset: asset.localIdentifier) {
                return CameraRollScanner.cleanName(CameraRollPolicy.disambiguate(displayName, CameraRollScanner.assetToken(asset.localIdentifier)), fallback: fallback)
            }
        }
        return CameraRollScanner.cleanName(displayName, fallback: fallback)
    }

    private func ensureFolder(_ session: MobileSession, _ asset: CameraRollAsset, _ remoteDir: String) throws -> String? {
        var ensured = Set(CameraRollPrefs.defaults.stringArray(forKey: CameraRollPrefs.ensuredFolders) ?? [])
        if ensured.contains(remoteDir) {
            return nil
        }
        var error: NSError?
        let answer = session.ensureFolder(remoteDir, error: &error)
        if let error = error {
            throw error
        }
        let folder = try CameraRollJSON.object(answer)
        if (folder["ok"] as? Bool) == true {
            ensured.insert(remoteDir)
            CameraRollPrefs.defaults.set(Array(ensured), forKey: CameraRollPrefs.ensuredFolders)
            return nil
        }
        return try applyResult(session, asset, folder)
    }

    private func applyResult(_ session: MobileSession, _ asset: CameraRollAsset, _ result: [String: Any]) throws -> String? {
        let id = asset.platformId
        if (result["ok"] as? Bool) == true {
            try store.transition(id, CameraRollPolicy.evUploadOk, [
                ("node_id", .text(result["node_id"] as? String ?? "")),
                ("uploaded_scope", .text(uploadScope)),
                ("chunk_cursor", .null),
                ("retry_count", .int(0)),
                ("last_error_code", .null)
            ])
            CameraRollPrefs.defaults.set(0, forKey: CameraRollPrefs.queueAttempts)
            return nil
        }
        let errorClass = result["error_class"] as? String ?? CameraRollPolicy.classTransient
        let errorCode = result["error_code"] as? String ?? ""
        let cursor = result["cursor"] as? String
        let retryAfter = (result["retry_after_seconds"] as? NSNumber)?.intValue ?? 0
        var values: [(String, CameraRollValue)] = [("last_error_code", .text(errorCode.isEmpty ? errorClass : errorCode))]
        if errorCode == CameraRollUploader.folderGone && asset.retryCount < CameraRollUploader.folderRetries {
            CameraRollPrefs.defaults.removeObject(forKey: CameraRollPrefs.ensuredFolders)
            values.append(("retry_count", .int(asset.retryCount + 1)))
            values += CameraRollUploader.keptCursor(cursor)
            try store.transition(id, CameraRollPolicy.evUploadRetry, values)
            return nil
        }
        switch errorClass {
        case "quota":
            values.append(("chunk_cursor", .null))
            try store.transition(id, CameraRollPolicy.evUploadRefused, values)
            discard(session, cursor)
            CameraRollPrefs.defaults.set(true, forKey: CameraRollPrefs.quotaStopped)
            CameraRollPrefs.defaults.set(errorCode.isEmpty ? "storage_limit" : errorCode, forKey: CameraRollPrefs.quotaCode)
            return "quota"
        case "permanent":
            values.append(("chunk_cursor", .null))
            try store.transition(id, CameraRollPolicy.evUploadRefused, values)
            discard(session, cursor)
            return nil
        case "local":
            values.append(("chunk_cursor", .null))
            try store.transition(id, CameraRollPolicy.evUnreadable, values)
            discard(session, cursor)
            return nil
        case CameraRollUploader.stopRateLimited:
            let until = CameraRollPolicy.rateLimitedUntil(
                now: CameraRollPrefs.nowMillis(),
                retryAfterSeconds: retryAfter,
                jitterMillis: Int.random(in: 0..<CameraRollPolicy.rateLimitJitterMillis)
            )
            values += CameraRollUploader.keptCursor(cursor)
            values.append(("not_before", .int(until)))
            try store.transition(id, CameraRollPolicy.evUploadRetry, values)
            CameraRollPrefs.defaults.set(until, forKey: CameraRollPrefs.rateLimitedUntil)
            return CameraRollUploader.stopRateLimited
        default:
            lastRetryAfterSeconds = retryAfter
            if CameraRollPolicy.counts(errorClass) {
                try strike(session, asset, code: errorCode.isEmpty ? errorClass : errorCode, cursor: cursor)
                return errorClass
            }
            values += CameraRollUploader.keptCursor(cursor)
            try store.transition(id, CameraRollPolicy.evUploadRetry, values)
            return errorClass
        }
    }

    private static func keptCursor(_ cursor: String?) -> [(String, CameraRollValue)] {
        guard let cursor = cursor else { return [] }
        return [("chunk_cursor", cursor.isEmpty ? .null : .text(cursor))]
    }

    private func discard(_ session: MobileSession, _ cursor: String?) {
        guard let cursor = cursor, !cursor.isEmpty else { return }
        try? session.discardCursor(cursor)
    }

    private func strike(_ session: MobileSession, _ asset: CameraRollAsset, code: String, cursor: String?) throws {
        if try store.strike(asset, code: code, cursor: cursor, now: CameraRollPrefs.nowMillis()) {
            discard(session, cursor)
        }
    }

    private func settle(_ stop: String) {
        let defaults = CameraRollPrefs.defaults
        let now = CameraRollPrefs.nowMillis()
        switch stop {
        case "":
            defaults.set(0, forKey: CameraRollPrefs.queueAttempts)
            let parkedUntil = (try? store.parkedUntil(now: now)) ?? 0
            if parkedUntil > 0 {
                state(CameraRollQueueState.paused, CameraRollUploader.stopRateLimited)
                continueLater(TimeInterval(parkedUntil - now) / 1000)
                return
            }
            state(CameraRollQueueState.idle, "")
        case CameraRollUploader.batchDone:
            state(CameraRollQueueState.idle, "")
            continueLater(CameraRollUploader.continueDelay)
        case CameraRollUploader.cancelled:
            state(CameraRollQueueState.idle, "")
        case CameraRollUploader.lostAccess:
            state(CameraRollQueueState.noAccess, "")
        case "quota":
            state(CameraRollQueueState.quotaReached, CameraRollPrefs.string(CameraRollPrefs.quotaCode))
        case "daily_limit":
            let resumeAt = now + CameraRollPolicy.untilNextUtcDay(now)
            defaults.set(resumeAt, forKey: CameraRollPrefs.queueResumeAt)
            state(CameraRollQueueState.paused, "daily_limit")
            continueLater(TimeInterval(resumeAt - now) / 1000)
        case "unauthorized":
            state(CameraRollQueueState.paused, "unauthorized")
            CameraRollWake.shared.schedule(after: 0)
        case CameraRollUploader.stopRateLimited:
            state(CameraRollQueueState.paused, CameraRollUploader.stopRateLimited)
            continueLater(TimeInterval(max(0, CameraRollPrefs.int(CameraRollPrefs.rateLimitedUntil) - now)) / 1000)
        default:
            backOff(reason: stop, retryAfterSeconds: lastRetryAfterSeconds)
        }
    }

    private func backOff(reason: String, retryAfterSeconds: Int) {
        let attempts = CameraRollPrefs.int(CameraRollPrefs.queueAttempts) + 1
        let delay = CameraRollWake.backoff(attempts: attempts, retryAfterSeconds: retryAfterSeconds)
        CameraRollPrefs.defaults.set(attempts, forKey: CameraRollPrefs.queueAttempts)
        CameraRollPrefs.defaults.set(CameraRollPrefs.nowMillis() + Int(delay * 1000), forKey: CameraRollPrefs.queueResumeAt)
        state(CameraRollQueueState.paused, reason)
        continueLater(delay)
    }

    private func state(_ value: String, _ reason: String) {
        CameraRollPrefs.defaults.set(value, forKey: CameraRollPrefs.queueState)
        CameraRollPrefs.defaults.set(reason, forKey: CameraRollPrefs.queueReason)
    }

    private static func jsonArray(_ values: [String]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: values)
        guard let text = String(data: data, encoding: .utf8) else {
            throw CameraRollFailure.badJSON
        }
        return text
    }
}
#endif
