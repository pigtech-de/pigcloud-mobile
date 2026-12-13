#if PIGCLOUD_CAMERA_ROLL
import Foundation
import UIKit
import BackgroundTasks
import Network

final class CameraRollConditions {
    static let shared = CameraRollConditions()
    private static let firstPathWait: TimeInterval = 3

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private let firstPath = DispatchSemaphore(value: 0)
    private var started = false
    private var current: String?
    private var batteryObserver: NSObjectProtocol?

    func start() {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()
        guard first else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            self?.update(CameraRollPlugin.describe(path))
        }
        monitor.start(queue: DispatchQueue(label: "de.pigcloud.app.cameraroll.path"))
        CameraRollPlugin.onMain {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        let observer = NotificationCenter.default.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.global(qos: .utility).async {
                self?.powerChanged()
            }
        }
        lock.lock()
        batteryObserver = observer
        lock.unlock()
    }

    private func update(_ value: String) {
        lock.lock()
        let previous = current
        current = value
        lock.unlock()
        if previous == nil {
            firstPath.signal()
        }
        guard previous != value else { return }
        if value == "unmetered" {
            CameraRollUploader.shared.kick()
        } else {
            CameraRollUploader.shared.conditionsLost()
        }
    }

    private func powerChanged() {
        if met() {
            CameraRollUploader.shared.kick()
        } else {
            CameraRollUploader.shared.conditionsLost()
        }
    }

    func network() -> String {
        start()
        lock.lock()
        let known = current
        lock.unlock()
        if let known = known {
            return known
        }
        _ = firstPath.wait(timeout: .now() + CameraRollConditions.firstPathWait)
        lock.lock()
        defer { lock.unlock() }
        return current ?? "none"
    }

    func met() -> Bool {
        guard network() == "unmetered" else { return false }
        return !CameraRollPrefs.bool(CameraRollPrefs.requiresCharging) || CameraRollPlugin.charging()
    }
}

enum CameraRollBackground {
    static let identifier = "de.pigcloud.app.cameraroll.upload"
    private static let earliestDelay: TimeInterval = 15 * 60
    private static let fileGrace: TimeInterval = 2
    private static let cancelGrace: TimeInterval = 1

    static func register() {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            CameraRollBackground.handle(processing)
        }
        if !registered {
            NSLog("PigCloud camera roll: %@ is not a permitted background task identifier", identifier as NSString)
        }
    }

    static func schedule() {
        guard CameraRollPrefs.uploadsAllowed() || CameraRollKeyStore().hasRetired() else {
            cancel()
            return
        }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = CameraRollPrefs.bool(CameraRollPrefs.requiresCharging)
        request.earliestBeginDate = Date(timeIntervalSinceNow: earliestDelay)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            NSLog("PigCloud camera roll: background task not scheduled: %@", error.localizedDescription as NSString)
        }
    }

    static func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }

    private static func handle(_ task: BGProcessingTask) {
        CameraRollUploader.shared.sweepWhenIdle()
        CameraRollPlugin.forgetRestoredEnrolment()
        CameraRollPlugin.reconcileStore()
        schedule()
        CameraRollConditions.shared.start()
        let completion = CameraRollTaskCompletion(task)
        task.expirationHandler = {
            completion.expire()
            CameraRollUploader.shared.expire()
            let timer = DispatchQueue.global(qos: .utility)
            timer.asyncAfter(deadline: .now() + CameraRollBackground.fileGrace) {
                CameraRollUploader.shared.cancelExpired()
                timer.asyncAfter(deadline: .now() + CameraRollBackground.cancelGrace) {
                    completion.finish()
                }
            }
        }
        CameraRollUploader.shared.runInBackground {
            completion.finish()
        }
    }
}

private final class CameraRollTaskCompletion {
    private let task: BGTask
    private let lock = NSLock()
    private var expired = false
    private var done = false

    init(_ task: BGTask) {
        self.task = task
    }

    func expire() {
        lock.lock()
        expired = true
        lock.unlock()
    }

    func finish() {
        lock.lock()
        let first = !done
        let success = !expired
        done = true
        lock.unlock()
        if first {
            task.setTaskCompleted(success: success)
        }
    }
}
#endif
