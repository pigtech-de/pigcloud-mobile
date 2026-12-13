#if PIGCLOUD_CAMERA_ROLL
import Foundation
import Photos

struct CameraRollSource {
    let resource: PHAssetResource
    let created: Int
    let scanned: CameraRollScanned
}

extension CameraRollPrefs {
    static let scanPass = "pigcloud.cameraRoll.scanPass"
    static let scanAccess = "pigcloud.cameraRoll.scanAccess"
    static let scanLastFullAt = "pigcloud.cameraRoll.scanLastFullAt"
    static let scanChangeToken = "pigcloud.cameraRoll.scanChangeToken"
}

enum CameraRollScanner {
    static let kindImage = "image"
    static let kindVideo = "video"
    static let kindLive = "live"

    static func access() -> String {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized:
            return CameraRollPolicy.accessFull
        case .limited:
            return CameraRollPolicy.accessPartial
        default:
            return CameraRollPolicy.accessNone
        }
    }

    static func scan(_ store: CameraRollQueue) throws -> String {
        let access = access()
        if access == CameraRollPolicy.accessNone {
            return access
        }
        let defaults = CameraRollPrefs.defaults
        let now = CameraRollPrefs.nowMillis()
        let pass = CameraRollPrefs.int(CameraRollPrefs.scanPass) + 1
        var full = CameraRollPolicy.needsFullScan(
            lastFullAt: CameraRollPrefs.int(CameraRollPrefs.scanLastFullAt),
            now: now,
            storedAccess: CameraRollPrefs.string(CameraRollPrefs.scanAccess),
            access: access
        )
        if !full {
            if #available(iOS 16.0, *) {
                full = try !incremental(store, pass: pass, access: access)
            } else {
                full = true
            }
        }
        if full {
            try fullScan(store, pass: pass, access: access)
            defaults.set(now, forKey: CameraRollPrefs.scanLastFullAt)
        }
        defaults.set(pass, forKey: CameraRollPrefs.scanPass)
        defaults.set(access, forKey: CameraRollPrefs.scanAccess)
        return access
    }

    private static func fullScan(_ store: CameraRollQueue, pass: Int, access: String) throws {
        let token = currentToken()
        let assets = PHAsset.fetchAssets(with: libraryOptions())
        for index in 0..<assets.count {
            try autoreleasepool {
                for source in sources(for: assets.object(at: index)) {
                    try store.recordSeen(source.scanned, pass: pass)
                }
            }
        }
        try store.markVanished(pass: pass, access: access)
        saveToken(token)
    }

    @available(iOS 16.0, *)
    private static func incremental(_ store: CameraRollQueue, pass: Int, access: String) throws -> Bool {
        guard let data = CameraRollPrefs.defaults.data(forKey: CameraRollPrefs.scanChangeToken),
              let since = try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: data) else {
            return false
        }
        let library = PHPhotoLibrary.shared()
        let token = currentToken()
        var touched = Set<String>()
        var deleted = Set<String>()
        do {
            for change in try library.fetchPersistentChanges(since: since) {
                let details = try change.changeDetails(for: .asset)
                touched.formUnion(details.insertedLocalIdentifiers)
                touched.formUnion(details.updatedLocalIdentifiers)
                deleted.formUnion(details.deletedLocalIdentifiers)
            }
        } catch {
            return false
        }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: Array(touched.union(deleted)), options: libraryOptions())
        var present = Set<String>()
        for index in 0..<fetched.count {
            try autoreleasepool {
                let asset = fetched.object(at: index)
                present.insert(asset.localIdentifier)
                for source in sources(for: asset) {
                    try store.recordSeen(source.scanned, pass: pass)
                }
            }
        }
        try store.markVanished(localIdentifiers: deleted.subtracting(present), access: access)
        saveToken(token)
        return true
    }

    private static func currentToken() -> Data? {
        if #available(iOS 16.0, *) {
            return try? NSKeyedArchiver.archivedData(withRootObject: PHPhotoLibrary.shared().currentChangeToken, requiringSecureCoding: true)
        }
        return nil
    }

    private static func saveToken(_ token: Data?) {
        if let token = token {
            CameraRollPrefs.defaults.set(token, forKey: CameraRollPrefs.scanChangeToken)
        } else {
            CameraRollPrefs.defaults.removeObject(forKey: CameraRollPrefs.scanChangeToken)
        }
    }

    static func resolve(_ asset: CameraRollAsset) -> CameraRollSource? {
        guard let found = PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: libraryOptions()).firstObject else {
            return nil
        }
        return sources(for: found).first { $0.scanned.platformId == asset.platformId }
    }

    static func libraryOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d || mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        options.includeAssetSourceTypes = .typeUserLibrary
        options.includeHiddenAssets = false
        options.includeAllBurstAssets = false
        return options
    }

    static func sources(for asset: PHAsset) -> [CameraRollSource] {
        let resources = PHAssetResource.assetResources(for: asset)
        func first(_ types: [PHAssetResourceType]) -> PHAssetResource? {
            for type in types {
                if let match = resources.first(where: { $0.type == type }) {
                    return match
                }
            }
            return nil
        }
        let id = asset.localIdentifier
        let date = Int((asset.modificationDate ?? asset.creationDate)?.timeIntervalSince1970 ?? 0)
        let created = Int(asset.creationDate?.timeIntervalSince1970 ?? 0)
        func source(_ resource: PHAssetResource, kind: String, base: String) -> CameraRollSource {
            let name = assembledName(base: base, ext: (resource.originalFilename as NSString).pathExtension, fallback: fallbackName(kind, id: id))
            return CameraRollSource(resource: resource, created: created, scanned: CameraRollScanned(platformId: kind + ":" + id, kind: kind, relativeDir: "", displayName: name, dateModified: date))
        }
        switch asset.mediaType {
        case .image:
            guard let still = first([.fullSizePhoto, .photo]) else { return [] }
            let base = stem(safeName((first([.photo]) ?? still).originalFilename, kind: kindImage, id: id))
            var found = [source(still, kind: kindImage, base: base)]
            if asset.mediaSubtypes.contains(.photoLive), let motion = first([.fullSizePairedVideo, .pairedVideo]) {
                found.append(source(motion, kind: kindLive, base: base))
            }
            return found
        case .video:
            guard let clip = first([.fullSizeVideo, .video]) else { return [] }
            let base = stem(safeName((first([.video]) ?? clip).originalFilename, kind: kindVideo, id: id))
            return [source(clip, kind: kindVideo, base: base)]
        default:
            return []
        }
    }

    static func assetToken(_ localIdentifier: String) -> String {
        let head = localIdentifier.split(separator: "/").first.map(String.init) ?? localIdentifier
        return head.isEmpty ? "asset" : head
    }

    static func fallbackName(_ kind: String, id: String) -> String {
        return (kind == kindImage ? "IMG_" : "VID_") + assetToken(id)
    }

    static func safeName(_ name: String, kind: String, id: String) -> String {
        return cleanName(name, fallback: fallbackName(kind, id: id))
    }

    static func assembledName(base: String, ext: String, fallback: String) -> String {
        let stem = cleanName(base, fallback: fallback)
        let suffix = cleanName(ext, fallback: "")
        return suffix.isEmpty ? stem : stem + "." + suffix
    }

    static func cleanName(_ name: String, fallback: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                continue
            default:
                kept.append(scalar == "/" || scalar == "\\" ? "_" : scalar)
            }
        }
        let cleaned = String(kept).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.allSatisfy({ $0 == "." }) {
            return fallback
        }
        return cleaned
    }

    static func stem(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return name }
        return String(name[..<dot])
    }

    static func extensionPart(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return "" }
        return String(name[dot...])
    }
}
#endif
