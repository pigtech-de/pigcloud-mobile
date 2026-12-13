#if PIGCLOUD_CAMERA_ROLL
import Foundation
import SQLite3

enum CameraRollPolicy {
    static let accessFull = "full"
    static let accessPartial = "partial"
    static let accessNone = "none"

    static let pending = "pending"
    static let uploading = "uploading"
    static let uploaded = "uploaded"
    static let failedPermanent = "failed_permanent"
    static let unknown = "unknown"
    static let tombstone = "tombstone"

    static let evChanged = "changed"
    static let evRestored = "restored"
    static let evRestoredUploaded = "restored_uploaded"
    static let evVanishedUploaded = "vanished_uploaded"
    static let evVanishedFull = "vanished_full"
    static let evVanishedPartial = "vanished_partial"
    static let evUploadStart = "upload_start"
    static let evUploadOk = "upload_ok"
    static let evUploadRetry = "upload_retry"
    static let evUploadRefused = "upload_refused"
    static let evUnreadable = "unreadable"
    static let evDuplicate = "duplicate"
    static let evRetryRequested = "retry_requested"
    static let evAccountChanged = "account_changed"

    static let transitions: [(String, String, String)] = [
        ("pending", "changed", "pending"),
        ("uploading", "changed", "pending"),
        ("uploaded", "changed", "pending"),
        ("failed_permanent", "changed", "pending"),
        ("unknown", "changed", "pending"),
        ("unknown", "restored", "pending"),
        ("unknown", "restored_uploaded", "uploaded"),
        ("pending", "vanished_uploaded", "tombstone"),
        ("uploading", "vanished_uploaded", "tombstone"),
        ("uploaded", "vanished_uploaded", "tombstone"),
        ("failed_permanent", "vanished_uploaded", "tombstone"),
        ("unknown", "vanished_uploaded", "tombstone"),
        ("pending", "vanished_full", "unknown"),
        ("uploading", "vanished_full", "unknown"),
        ("failed_permanent", "vanished_full", "unknown"),
        ("pending", "vanished_partial", "unknown"),
        ("uploading", "vanished_partial", "unknown"),
        ("uploaded", "vanished_partial", "unknown"),
        ("failed_permanent", "vanished_partial", "unknown"),
        ("pending", "upload_start", "uploading"),
        ("uploading", "upload_ok", "uploaded"),
        ("uploading", "upload_retry", "pending"),
        ("uploading", "upload_refused", "failed_permanent"),
        ("uploading", "unreadable", "unknown"),
        ("pending", "unreadable", "unknown"),
        ("pending", "duplicate", "uploaded"),
        ("uploading", "duplicate", "uploaded"),
        ("failed_permanent", "retry_requested", "pending"),
        ("uploaded", "account_changed", "pending")
    ]

    static let maxIdenticalFailures = 5
    static let giveUpSpanMillis = 24 * 60 * 60 * 1000
    static let gaveUpRetryMillis = 24 * 60 * 60 * 1000
    static let gaveUpPrefix = "gave_up:"
    static let classTransient = "transient"
    static let ioError = "io_error"
    static let interrupted = "interrupted"
    static let photosUnavailable = "photos_unavailable"

    static let paceUploadsPerHour = 2400
    static let paceSpacingMillis = 60 * 60 * 1000 / paceUploadsPerHour
    static let rateLimitMinMillis = 60 * 1000
    static let rateLimitMaxMillis = 60 * 60 * 1000
    static let rateLimitJitterMillis = 30 * 1000
    static let batchMillis = 8 * 60 * 1000
    static let fullScanIntervalMillis = 24 * 60 * 60 * 1000

    static func next(_ from: String, _ event: String) -> String {
        for row in transitions where row.0 == from && row.1 == event {
            return row.2
        }
        return from
    }

    static func vanishEvent(access: String, uploaded: Bool) -> String {
        if access != accessFull {
            return evVanishedPartial
        }
        return uploaded ? evVanishedUploaded : evVanishedFull
    }

    static func needsFullScan(lastFullAt: Int, now: Int, storedAccess: String, access: String) -> Bool {
        if lastFullAt <= 0 || now - lastFullAt >= fullScanIntervalMillis || now < lastFullAt {
            return true
        }
        return storedAccess != access
    }

    static func disambiguate(_ displayName: String, _ id: String) -> String {
        guard let dot = displayName.lastIndex(of: "."), dot > displayName.startIndex else {
            return "\(displayName) (\(id))"
        }
        return "\(displayName[..<dot]) (\(id))\(displayName[dot...])"
    }

    static func counts(_ errorClass: String) -> Bool {
        return errorClass == classTransient
    }

    static func strikes(previousCode: String?, previousCount: Int, code: String) -> Int {
        return code == previousCode ? previousCount + 1 : 1
    }

    static func firstStrikeAt(previousCode: String?, previousFirstAt: Int, code: String, now: Int) -> Int {
        return code == previousCode && previousFirstAt > 0 ? previousFirstAt : now
    }

    static func givesUp(strikes: Int, code: String, firstStrikeAt: Int, now: Int) -> Bool {
        if strikes < maxIdenticalFailures {
            return false
        }
        return code == ioError || now - firstStrikeAt >= giveUpSpanMillis
    }

    static func dailyRetryDue(lastRetryAt: Int, now: Int) -> Bool {
        return lastRetryAt <= 0 || now < lastRetryAt || now - lastRetryAt >= gaveUpRetryMillis
    }

    static func paceDelay(lastStart: Int, now: Int) -> Int {
        if lastStart <= 0 || now < lastStart {
            return 0
        }
        return max(0, lastStart + paceSpacingMillis - now)
    }

    static func rateLimitedUntil(now: Int, retryAfterSeconds: Int, jitterMillis: Int) -> Int {
        let wait = min(max(retryAfterSeconds * 1000, rateLimitMinMillis), rateLimitMaxMillis)
        return now + wait + min(max(jitterMillis, 0), rateLimitJitterMillis)
    }

    static func blendRate(previous: Int, bytes: Int, millis: Int) -> Int {
        if bytes <= 0 || millis <= 0 {
            return previous
        }
        let sample = bytes * 1000 / millis
        return previous <= 0 ? sample : (previous * 3 + sample) / 4
    }

    static func untilNextUtcDay(_ now: Int) -> Int {
        let day = 24 * 60 * 60 * 1000
        return day - (now % day) + 60_000
    }

    static let retiredRejectedLimit = 24
    static let cloudTagsHoldMillis = 10 * 60 * 1000
    static let cloudTagsMaxAgeSeconds = 14 * 24 * 60 * 60
    static let cloudTagsMaxRows = 200_000
    static let cloudTagsPageMax = 1000
    static let confirmWaitSeconds: TimeInterval = 5 * 60

    static let adoptionPass = 1

    static func adoptable(createdSeconds: Int, cutoffSeconds: Int, firstPass: Int) -> Bool {
        return cutoffSeconds > 0 && createdSeconds > 0 && createdSeconds <= cutoffSeconds && firstPass <= adoptionPass
    }

    static func cloudTagsExpired(cutoffSeconds: Int, nowSeconds: Int, unchecked: Int) -> Bool {
        return cutoffSeconds > 0 && (unchecked == 0 || nowSeconds < cutoffSeconds || nowSeconds - cutoffSeconds >= cloudTagsMaxAgeSeconds)
    }

    static func isCloudTag(_ tag: String, _ nodeId: String) -> Bool {
        return tag.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
            && nodeId.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil
    }

    static func hostOf(_ endpoint: String) -> String? {
        guard let parts = URLComponents(string: endpoint), parts.scheme == "https", let host = parts.host, !host.isEmpty else {
            return nil
        }
        return parts.port.map { host + ":" + String($0) } ?? host
    }
}

struct CameraRollAsset {
    var platformId: String
    var kind: String
    var relativeDir: String
    var displayName: String
    var dateModified: Int
    var size: Int
    var contentHash: String?
    var nodeId: String?
    var remotePath: String?
    var status: String
    var chunkCursor: String?
    var retryCount: Int
    var lastErrorCode: String?
    var firstStrikeAt: Int
    var uploadedScope: String?
    var firstPass: Int

    var localIdentifier: String {
        guard let colon = platformId.firstIndex(of: ":") else { return platformId }
        return String(platformId[platformId.index(after: colon)...])
    }
}

struct CameraRollScanned {
    var platformId: String
    var kind: String
    var relativeDir: String
    var displayName: String
    var dateModified: Int
}

struct CameraRollCounts {
    var pending = 0
    var uploaded = 0
    var failed = 0
    var unknown = 0
}

enum CameraRollValue {
    case text(String)
    case int(Int)
    case null
}

enum CameraRollQueueError: Error {
    case open
    case sql(String)
}

final class CameraRollQueue {
    static let shared = CameraRollQueue()

    private static let columns = "platform_id, kind, relative_dir, display_name, date_modified, size, content_hash, node_id, remote_path, status, chunk_cursor, retry_count, last_error_code, first_strike_at, uploaded_scope, first_pass"
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?

    private func open() throws -> OpaquePointer {
        if let db = db {
            return db
        }
        let path = try CameraRollPaths.excludedDirectory("queue").appendingPathComponent("camera_roll.db").path
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let opened = handle else {
            sqlite3_close(handle)
            throw CameraRollQueueError.open
        }
        let schema = [
            "CREATE TABLE IF NOT EXISTS assets (platform_id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, relative_dir TEXT NOT NULL, display_name TEXT NOT NULL, date_modified INTEGER NOT NULL, size INTEGER NOT NULL, content_hash TEXT, node_id TEXT, remote_path TEXT, status TEXT NOT NULL, chunk_cursor TEXT, retry_count INTEGER NOT NULL DEFAULT 0, last_error_code TEXT, seen_pass INTEGER NOT NULL DEFAULT 0, not_before INTEGER NOT NULL DEFAULT 0, first_strike_at INTEGER NOT NULL DEFAULT 0, uploaded_scope TEXT, first_pass INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL)",
            "CREATE INDEX IF NOT EXISTS assets_status ON assets (status, retry_count, date_modified)",
            "CREATE INDEX IF NOT EXISTS assets_hash ON assets (content_hash)",
            "CREATE INDEX IF NOT EXISTS assets_remote_path ON assets (remote_path)",
            "CREATE TABLE IF NOT EXISTS cloud_tags (scope TEXT NOT NULL, tag TEXT NOT NULL, node_id TEXT NOT NULL, PRIMARY KEY (scope, tag))"
        ]
        for statement in schema where sqlite3_exec(opened, statement, nil, nil, nil) != SQLITE_OK {
            let message = String(cString: sqlite3_errmsg(opened))
            sqlite3_close(opened)
            throw CameraRollQueueError.sql(message)
        }
        do {
            try CameraRollPaths.protect(path)
        } catch {
            sqlite3_close(opened)
            throw error
        }
        db = opened
        return opened
    }

    private func prepare(_ sql: String, _ args: [CameraRollValue]) throws -> OpaquePointer {
        let handle = try open()
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared else {
            sqlite3_finalize(prepared)
            throw CameraRollQueueError.sql(String(cString: sqlite3_errmsg(handle)))
        }
        for (index, arg) in args.enumerated() {
            let slot = Int32(index + 1)
            switch arg {
            case .text(let value):
                sqlite3_bind_text(statement, slot, value, -1, CameraRollQueue.transient)
            case .int(let value):
                sqlite3_bind_int64(statement, slot, Int64(value))
            case .null:
                sqlite3_bind_null(statement, slot)
            }
        }
        return statement
    }

    private func execute(_ sql: String, _ args: [CameraRollValue] = []) throws {
        lock.lock()
        defer { lock.unlock() }
        let statement = try prepare(sql, args)
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE || code == SQLITE_ROW else {
            throw CameraRollQueueError.sql(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func select<T>(_ sql: String, _ args: [CameraRollValue], _ read: (OpaquePointer) -> T) throws -> [T] {
        lock.lock()
        defer { lock.unlock() }
        let statement = try prepare(sql, args)
        defer { sqlite3_finalize(statement) }
        var rows: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_ROW {
                rows.append(read(statement))
            } else if code == SQLITE_DONE {
                return rows
            } else {
                throw CameraRollQueueError.sql(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL, let raw = sqlite3_column_text(statement, column) else {
            return nil
        }
        return String(cString: raw)
    }

    private static func int(_ statement: OpaquePointer, _ column: Int32) -> Int {
        return Int(sqlite3_column_int64(statement, column))
    }

    private static func read(_ statement: OpaquePointer) -> CameraRollAsset {
        return CameraRollAsset(
            platformId: text(statement, 0) ?? "",
            kind: text(statement, 1) ?? "",
            relativeDir: text(statement, 2) ?? "",
            displayName: text(statement, 3) ?? "",
            dateModified: int(statement, 4),
            size: int(statement, 5),
            contentHash: text(statement, 6),
            nodeId: text(statement, 7),
            remotePath: text(statement, 8),
            status: text(statement, 9) ?? CameraRollPolicy.pending,
            chunkCursor: text(statement, 10),
            retryCount: int(statement, 11),
            lastErrorCode: text(statement, 12),
            firstStrikeAt: int(statement, 13),
            uploadedScope: text(statement, 14),
            firstPass: int(statement, 15)
        )
    }

    private func assets(_ condition: String, _ args: [CameraRollValue], suffix: String = "") throws -> [CameraRollAsset] {
        return try select("SELECT \(CameraRollQueue.columns) FROM assets WHERE \(condition) \(suffix)", args, CameraRollQueue.read)
    }

    private func find(_ platformId: String) throws -> CameraRollAsset? {
        return try assets("platform_id = ?", [.text(platformId)]).first
    }

    func update(_ platformId: String, _ values: [(String, CameraRollValue)]) throws {
        guard !values.isEmpty else { return }
        let assignments = values.map { "\($0.0) = ?" }.joined(separator: ", ")
        try execute("UPDATE assets SET \(assignments) WHERE platform_id = ?", values.map { $0.1 } + [.text(platformId)])
    }

    func recordSeen(_ seen: CameraRollScanned, pass: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        let now = CameraRollPrefs.nowMillis()
        guard let existing = try find(seen.platformId) else {
            try execute(
                "INSERT INTO assets (platform_id, kind, relative_dir, display_name, date_modified, size, status, seen_pass, first_pass, updated_at) VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?)",
                [.text(seen.platformId), .text(seen.kind), .text(seen.relativeDir), .text(seen.displayName), .int(seen.dateModified), .text(CameraRollPolicy.pending), .int(pass), .int(pass), .int(now)]
            )
            return
        }
        var values: [(String, CameraRollValue)] = [
            ("kind", .text(seen.kind)),
            ("relative_dir", .text(seen.relativeDir)),
            ("display_name", .text(seen.displayName)),
            ("date_modified", .int(seen.dateModified)),
            ("seen_pass", .int(pass)),
            ("updated_at", .int(now))
        ]
        var event: String?
        if existing.dateModified != seen.dateModified {
            event = CameraRollPolicy.evChanged
            values.append(("chunk_cursor", .null))
            values.append(("retry_count", .int(0)))
        } else if existing.status == CameraRollPolicy.unknown {
            event = existing.nodeId != nil ? CameraRollPolicy.evRestoredUploaded : CameraRollPolicy.evRestored
        }
        if let event = event {
            values.append(("status", .text(CameraRollPolicy.next(existing.status, event))))
        }
        try update(seen.platformId, values)
    }

    func markVanished(pass: Int, access: String) throws {
        try vanish(try assets("seen_pass <> ? AND status <> ?", [.int(pass), .text(CameraRollPolicy.tombstone)]), access: access)
    }

    func markVanished(localIdentifiers: Set<String>, access: String) throws {
        guard !localIdentifiers.isEmpty else { return }
        let rows = try assets("status <> ?", [.text(CameraRollPolicy.tombstone)]).filter { localIdentifiers.contains($0.localIdentifier) }
        try vanish(rows, access: access)
    }

    private func vanish(_ rows: [CameraRollAsset], access: String) throws {
        lock.lock()
        defer { lock.unlock() }
        for asset in rows {
            let to = CameraRollPolicy.next(asset.status, CameraRollPolicy.vanishEvent(access: access, uploaded: asset.nodeId != nil))
            if to == asset.status {
                continue
            }
            try update(asset.platformId, [("status", .text(to)), ("chunk_cursor", .null), ("updated_at", .int(CameraRollPrefs.nowMillis()))])
        }
    }

    func nextPending(now: Int) throws -> CameraRollAsset? {
        return try assets("status = ? AND not_before <= ?", [.text(CameraRollPolicy.pending), .int(now)], suffix: "ORDER BY retry_count ASC, date_modified ASC LIMIT 1").first
    }

    func parkedUntil(now: Int) throws -> Int {
        let found = try select("SELECT MIN(not_before) FROM assets WHERE status = ? AND not_before > ?", [.text(CameraRollPolicy.pending), .int(now)]) { statement in
            sqlite3_column_type(statement, 0) == SQLITE_NULL ? 0 : CameraRollQueue.int(statement, 0)
        }
        return found.first ?? 0
    }

    func pendingBytes() throws -> Int {
        let sums = try select(
            "SELECT SUM(size), SUM(CASE WHEN size = 0 THEN 1 ELSE 0 END), (SELECT AVG(size) FROM assets WHERE node_id IS NOT NULL AND size > 0) FROM assets WHERE status IN ('pending', 'uploading')",
            []
        ) { statement in
            (CameraRollQueue.int(statement, 0), CameraRollQueue.int(statement, 1), CameraRollQueue.int(statement, 2))
        }
        guard let row = sums.first else { return 0 }
        let (known, unsized, average) = row
        if unsized > 0 && average <= 0 {
            return 0
        }
        return known + unsized * average
    }

    func transition(_ platformId: String, _ event: String, _ extra: [(String, CameraRollValue)] = []) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let asset = try find(platformId) else { return }
        try update(platformId, extra + [("status", .text(CameraRollPolicy.next(asset.status, event))), ("updated_at", .int(CameraRollPrefs.nowMillis()))])
    }

    func requeueInterrupted() throws {
        lock.lock()
        defer { lock.unlock() }
        let now = CameraRollPrefs.nowMillis()
        for asset in try assets("status = ?", [.text(CameraRollPolicy.uploading)]) {
            _ = try strike(asset, code: CameraRollPolicy.interrupted, cursor: asset.chunkCursor, now: now)
        }
    }

    func strike(_ asset: CameraRollAsset, code: String, cursor: String?, now: Int) throws -> Bool {
        let strikes = CameraRollPolicy.strikes(previousCode: asset.lastErrorCode, previousCount: asset.retryCount, code: code)
        let firstAt = CameraRollPolicy.firstStrikeAt(previousCode: asset.lastErrorCode, previousFirstAt: asset.firstStrikeAt, code: code, now: now)
        var values: [(String, CameraRollValue)] = [("retry_count", .int(strikes)), ("first_strike_at", .int(firstAt))]
        if CameraRollPolicy.givesUp(strikes: strikes, code: code, firstStrikeAt: firstAt, now: now) {
            values.append(("last_error_code", .text(CameraRollPolicy.gaveUpPrefix + code)))
            values.append(("chunk_cursor", .null))
            try transition(asset.platformId, CameraRollPolicy.evUploadRefused, values)
            return true
        }
        values.append(("last_error_code", .text(code)))
        if let cursor = cursor {
            values.append(("chunk_cursor", cursor.isEmpty ? .null : .text(cursor)))
        }
        try transition(asset.platformId, CameraRollPolicy.evUploadRetry, values)
        return false
    }

    func dropCursors() throws {
        try execute("UPDATE assets SET chunk_cursor = NULL WHERE chunk_cursor IS NOT NULL")
    }

    func resetPasses() throws {
        try execute("UPDATE assets SET seen_pass = 0, first_pass = 0")
    }

    func adoptScope(_ scope: String) throws {
        lock.lock()
        defer { lock.unlock() }
        for asset in try assets("node_id IS NOT NULL AND (uploaded_scope IS NULL OR uploaded_scope <> ?)", [.text(scope)]) {
            try transition(asset.platformId, CameraRollPolicy.evAccountChanged, [
                ("node_id", .null),
                ("uploaded_scope", .null),
                ("remote_path", .null),
                ("retry_count", .int(0)),
                ("last_error_code", .null),
                ("first_strike_at", .int(0))
            ])
        }
    }

    func retryRefused(_ errorCode: String) throws {
        try retryFailed { $0 == errorCode }
    }

    func retryGaveUp() throws {
        try retryFailed { $0?.hasPrefix(CameraRollPolicy.gaveUpPrefix) ?? false }
    }

    private func retryFailed(_ matches: (String?) -> Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        for asset in try assets("status = ?", [.text(CameraRollPolicy.failedPermanent)]) where matches(asset.lastErrorCode) {
            try transition(asset.platformId, CameraRollPolicy.evRetryRequested, [("last_error_code", .null), ("retry_count", .int(0)), ("first_strike_at", .int(0))])
        }
    }

    func uploadedWithHash(_ hash: String, except platformId: String, scope: String) throws -> CameraRollAsset? {
        return try assets(
            "content_hash = ? AND node_id IS NOT NULL AND uploaded_scope = ? AND platform_id <> ?",
            [.text(hash), .text(scope), .text(platformId)],
            suffix: "LIMIT 1"
        ).first
    }

    func remotePathTaken(_ remotePath: String, exceptAsset localIdentifier: String) throws -> Bool {
        return try !assets(
            "remote_path = ? AND substr(platform_id, instr(platform_id, ':') + 1) <> ?",
            [.text(remotePath), .text(localIdentifier)],
            suffix: "LIMIT 1"
        ).isEmpty
    }

    func siblings(of asset: CameraRollAsset) throws -> [CameraRollAsset] {
        return try assets(
            "substr(platform_id, instr(platform_id, ':') + 1) = ? AND platform_id <> ?",
            [.text(asset.localIdentifier), .text(asset.platformId)]
        )
    }

    func heldCursors() throws -> [String] {
        return try select("SELECT chunk_cursor FROM assets WHERE chunk_cursor IS NOT NULL AND status = ?", [.text(CameraRollPolicy.pending)]) { statement in
            CameraRollQueue.text(statement, 0) ?? ""
        }
    }

    func importTags(scope: String, tags: [(String, String)], maxRows: Int) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        let held = try select("SELECT COUNT(*) FROM cloud_tags WHERE scope = ?", [.text(scope)]) { CameraRollQueue.int($0, 0) }.first ?? 0
        var added = 0
        try execute("BEGIN IMMEDIATE")
        do {
            for (tag, nodeId) in tags where held + added < maxRows {
                try execute("INSERT OR IGNORE INTO cloud_tags (scope, tag, node_id) VALUES (?, ?, ?)", [.text(scope), .text(tag), .text(nodeId)])
                if sqlite3_changes(db) > 0 {
                    added += 1
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        return added
    }

    func hasCloudTags(_ scope: String) throws -> Bool {
        return try !select("SELECT 1 FROM cloud_tags WHERE scope = ? LIMIT 1", [.text(scope)]) { _ in true }.isEmpty
    }

    func cloudNode(_ scope: String, tag: String) throws -> String? {
        return try select("SELECT node_id FROM cloud_tags WHERE scope = ? AND tag = ? LIMIT 1", [.text(scope), .text(tag)]) { CameraRollQueue.text($0, 0) }.first ?? nil
    }

    func wipeCloudTags() throws {
        try execute("DELETE FROM cloud_tags")
    }

    func unsettled() throws -> Int {
        return try select("SELECT COUNT(*) FROM assets WHERE status IN ('pending', 'uploading')", []) { CameraRollQueue.int($0, 0) }.first ?? 0
    }

    func counts() throws -> CameraRollCounts {
        let found = try select(
            "SELECT SUM(CASE WHEN status IN ('pending', 'uploading') THEN 1 ELSE 0 END), SUM(CASE WHEN node_id IS NOT NULL THEN 1 ELSE 0 END), SUM(CASE WHEN status = 'failed_permanent' THEN 1 ELSE 0 END), SUM(CASE WHEN status = 'unknown' THEN 1 ELSE 0 END) FROM assets",
            []
        ) { statement in
            CameraRollCounts(
                pending: CameraRollQueue.int(statement, 0),
                uploaded: CameraRollQueue.int(statement, 1),
                failed: CameraRollQueue.int(statement, 2),
                unknown: CameraRollQueue.int(statement, 3)
            )
        }
        return found.first ?? CameraRollCounts()
    }
}
#endif
