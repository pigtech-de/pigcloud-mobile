#if PIGCLOUD_CAMERA_ROLL
import Foundation
import Photos
import CryptoKit

extension CameraRollPaths {
    static func excludedDirectory(_ name: String) throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var url = base.appendingPathComponent("pigcloud-camera-roll", isDirectory: true).appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        try protect(url.path)
        return url
    }

    static func protect(_ path: String) throws {
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
    }

    static func exportDir() throws -> URL {
        return try excludedDirectory("export")
    }
}

enum CameraRollExportError: Error {
    case photos(NSError)
    case io(Error)
    case cancelled
}

struct CameraRollExport {
    let url: URL
    let sha256: String
    let size: Int
}

private final class CameraRollExportOutcome {
    let lock = NSLock()
    var error: Error?
    var writeError: Error?
    var closed = false
    var hasher = SHA256()
    var size = 0
}

enum CameraRollExporter {
    private static let pollInterval: TimeInterval = 1
    private static let cancelWait: TimeInterval = 5

    static func export(_ resource: PHAssetResource, platformId: String, shouldStop: @escaping () -> Bool) throws -> CameraRollExport {
        let target: URL
        do {
            target = try CameraRollPaths.exportDir().appendingPathComponent(fileName(platformId: platformId, original: resource.originalFilename))
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
        } catch {
            throw CameraRollExportError.io(error)
        }
        let handle: FileHandle
        do {
            guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            var excluded = target
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try excluded.setResourceValues(values)
            try CameraRollPaths.protect(target.path)
            handle = try FileHandle(forWritingTo: target)
        } catch {
            remove(target)
            throw CameraRollExportError.io(error)
        }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let outcome = CameraRollExportOutcome()
        let done = DispatchSemaphore(value: 0)
        let manager = PHAssetResourceManager.default()
        let request = manager.requestData(for: resource, options: options, dataReceivedHandler: { data in
            outcome.lock.lock()
            defer { outcome.lock.unlock() }
            guard !outcome.closed, outcome.writeError == nil else { return }
            do {
                try handle.write(contentsOf: data)
                outcome.hasher.update(data: data)
                outcome.size += data.count
            } catch {
                outcome.writeError = error
            }
        }, completionHandler: { error in
            outcome.lock.lock()
            outcome.error = error
            outcome.lock.unlock()
            done.signal()
        })
        var stopped = false
        while done.wait(timeout: .now() + pollInterval) == .timedOut {
            if shouldStop() {
                stopped = true
                manager.cancelDataRequest(request)
                _ = done.wait(timeout: .now() + cancelWait)
                break
            }
        }
        outcome.lock.lock()
        outcome.closed = true
        let failure = outcome.error
        let writeFailure = outcome.writeError
        let digest = outcome.hasher.finalize()
        let size = outcome.size
        outcome.lock.unlock()
        try? handle.close()
        if stopped {
            remove(target)
            throw CameraRollExportError.cancelled
        }
        if let failure = failure {
            remove(target)
            throw CameraRollExportError.photos(failure as NSError)
        }
        if let writeFailure = writeFailure {
            remove(target)
            throw CameraRollExportError.io(writeFailure)
        }
        return CameraRollExport(url: target, sha256: digest.map { String(format: "%02x", $0) }.joined(), size: size)
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    static func sweep() {
        guard let dir = try? CameraRollPaths.exportDir(),
              let left = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        for file in left {
            remove(file)
        }
    }

    static func fileName(platformId: String, original: String) -> String {
        let id = SHA256.hash(data: Data(platformId.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        let ext = (original as NSString).pathExtension
        return ext.isEmpty ? id : id + "." + ext
    }
}
#endif
