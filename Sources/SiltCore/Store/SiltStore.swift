import Foundation
import GRDB

public enum QuarantineBatchStatus: String, Sendable, Codable {
    case active
    case restored
    case purged
    case partiallyPurged = "partially_purged"
}

public enum QuarantineItemStatus: String, Sendable, Codable {
    case quarantined
    case restored
    case purged
    case failed
}

public struct QuarantineBatchRecord: Sendable, Codable, FetchableRecord, PersistableRecord, Identifiable, Hashable {
    public static let databaseTableName = "quarantine_batches"

    public var id: String { batchID }
    public var batchID: String
    public var createdAt: Date
    public var status: String
    public var totalPhysicalBytes: Int64
    public var itemCount: Int
    public var note: String?

    public init(
        batchID: String,
        createdAt: Date,
        status: QuarantineBatchStatus,
        totalPhysicalBytes: UInt64,
        itemCount: Int,
        note: String? = nil
    ) {
        self.batchID = batchID
        self.createdAt = createdAt
        self.status = status.rawValue
        self.totalPhysicalBytes = Int64(bitPattern: totalPhysicalBytes)
        self.itemCount = itemCount
        self.note = note
    }

    public var batchStatus: QuarantineBatchStatus {
        QuarantineBatchStatus(rawValue: status) ?? .active
    }

    public var physicalBytesUInt64: UInt64 {
        UInt64(bitPattern: totalPhysicalBytes)
    }

    enum CodingKeys: String, CodingKey {
        case batchID = "batch_id"
        case createdAt = "created_at"
        case status
        case totalPhysicalBytes = "total_physical_bytes"
        case itemCount = "item_count"
        case note
    }
}

public struct QuarantineItemRecord: Sendable, Codable, FetchableRecord, PersistableRecord, Identifiable, Hashable {
    public static let databaseTableName = "quarantine_items"

    public var id: String { itemID }
    public var itemID: String
    public var batchID: String
    public var originalPath: String
    public var quarantinePath: String
    public var ruleID: String?
    public var physicalBytes: Int64
    public var logicalBytes: Int64
    public var quarantinedAt: Date
    public var status: String
    public var completedAt: Date?
    public var errorMessage: String?

    public init(
        itemID: String,
        batchID: String,
        originalPath: String,
        quarantinePath: String,
        ruleID: String?,
        physicalBytes: UInt64,
        logicalBytes: UInt64,
        quarantinedAt: Date,
        status: QuarantineItemStatus,
        completedAt: Date? = nil,
        errorMessage: String? = nil
    ) {
        self.itemID = itemID
        self.batchID = batchID
        self.originalPath = originalPath
        self.quarantinePath = quarantinePath
        self.ruleID = ruleID
        self.physicalBytes = Int64(bitPattern: physicalBytes)
        self.logicalBytes = Int64(bitPattern: logicalBytes)
        self.quarantinedAt = quarantinedAt
        self.status = status.rawValue
        self.completedAt = completedAt
        self.errorMessage = errorMessage
    }

    public var itemStatus: QuarantineItemStatus {
        QuarantineItemStatus(rawValue: status) ?? .quarantined
    }

    public var physicalBytesUInt64: UInt64 {
        UInt64(bitPattern: physicalBytes)
    }

    public var logicalBytesUInt64: UInt64 {
        UInt64(bitPattern: logicalBytes)
    }

    enum CodingKeys: String, CodingKey {
        case itemID = "item_id"
        case batchID = "batch_id"
        case originalPath = "original_path"
        case quarantinePath = "quarantine_path"
        case ruleID = "rule_id"
        case physicalBytes = "physical_bytes"
        case logicalBytes = "logical_bytes"
        case quarantinedAt = "quarantined_at"
        case status
        case completedAt = "completed_at"
        case errorMessage = "error_message"
    }
}

public struct AuditLogEntry: Sendable, Codable, FetchableRecord, MutablePersistableRecord, Identifiable, Hashable {
    public static let databaseTableName = "audit_log"

    public var id: Int64?
    public var timestamp: Date
    public var action: String
    public var batchID: String?
    public var ruleID: String?
    public var targetPath: String
    public var bytesAffected: Int64
    public var status: String
    public var detail: String?

    public init(
        id: Int64? = nil,
        timestamp: Date = Date(),
        action: String,
        batchID: String? = nil,
        ruleID: String? = nil,
        targetPath: String,
        bytesAffected: UInt64 = 0,
        status: String,
        detail: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.action = action
        self.batchID = batchID
        self.ruleID = ruleID
        self.targetPath = targetPath
        self.bytesAffected = Int64(bitPattern: bytesAffected)
        self.status = status
        self.detail = detail
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }

    public var bytesAffectedUInt64: UInt64 {
        UInt64(bitPattern: bytesAffected)
    }

    enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case action
        case batchID = "batch_id"
        case ruleID = "rule_id"
        case targetPath = "target_path"
        case bytesAffected = "bytes_affected"
        case status
        case detail
    }
}

public struct DirectoryRollupRecord: Sendable, Codable, FetchableRecord, PersistableRecord, Hashable {
    public static let databaseTableName = "directory_rollups"

    public var path: String
    public var physicalBytes: Int64
    public var logicalBytes: Int64
    public var fileCount: Int
    public var dirCount: Int
    public var mtimeSec: Int64
    public var updatedAt: Date

    public init(
        path: String,
        physicalBytes: UInt64,
        logicalBytes: UInt64,
        fileCount: Int,
        dirCount: Int,
        mtimeSec: Int64,
        updatedAt: Date = Date()
    ) {
        self.path = path
        self.physicalBytes = Int64(bitPattern: physicalBytes)
        self.logicalBytes = Int64(bitPattern: logicalBytes)
        self.fileCount = fileCount
        self.dirCount = dirCount
        self.mtimeSec = mtimeSec
        self.updatedAt = updatedAt
    }

    public var physicalBytesUInt64: UInt64 { UInt64(bitPattern: physicalBytes) }
    public var logicalBytesUInt64: UInt64 { UInt64(bitPattern: logicalBytes) }

    enum CodingKeys: String, CodingKey {
        case path
        case physicalBytes = "physical_bytes"
        case logicalBytes = "logical_bytes"
        case fileCount = "file_count"
        case dirCount = "dir_count"
        case mtimeSec = "mtime_sec"
        case updatedAt = "updated_at"
    }
}

public struct StoreHealthReport: Sendable, Codable, Hashable {
    public let databasePath: String
    public let journalMode: String
    public let integrityOK: Bool
    public let auditLogCount: Int
    public let activeQuarantineBatchCount: Int
    public let directoryRollupCount: Int
}

/// GRDB-backed SQLite store in WAL mode storing directory rollups, quarantine manifests,
/// and an immutable append-only audit log.
public final class SiltStore: Sendable {
    public let databasePath: String
    private let dbPool: DatabasePool

    public static var defaultDatabasePath: String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: "\(NSHomeDirectory())/Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Silt", isDirectory: true)
            .appendingPathComponent("silt.sqlite")
            .path
    }

    public init(databasePath: String = SiltStore.defaultDatabasePath) throws {
        self.databasePath = databasePath
        let parentURL = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)

        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5.0)
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
        }

        self.dbPool = try DatabasePool(path: databasePath, configuration: config)
        try Self.migrate(dbPool)
    }

    private static func migrate(_ pool: DatabasePool) throws {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial_schema") { db in
            try db.create(table: "directory_rollups", ifNotExists: true) { t in
                t.primaryKey("path", .text)
                t.column("physical_bytes", .integer).notNull()
                t.column("logical_bytes", .integer).notNull()
                t.column("file_count", .integer).notNull()
                t.column("dir_count", .integer).notNull()
                t.column("mtime_sec", .integer).notNull()
                t.column("updated_at", .datetime).notNull()
            }

            try db.create(table: "quarantine_batches", ifNotExists: true) { t in
                t.primaryKey("batch_id", .text)
                t.column("created_at", .datetime).notNull()
                t.column("status", .text).notNull()
                t.column("total_physical_bytes", .integer).notNull()
                t.column("item_count", .integer).notNull()
                t.column("note", .text)
            }

            try db.create(table: "quarantine_items", ifNotExists: true) { t in
                t.primaryKey("item_id", .text)
                t.column("batch_id", .text).notNull()
                    .indexed()
                    .references("quarantine_batches", column: "batch_id", onDelete: .cascade)
                t.column("original_path", .text).notNull()
                t.column("quarantine_path", .text).notNull()
                t.column("rule_id", .text)
                t.column("physical_bytes", .integer).notNull()
                t.column("logical_bytes", .integer).notNull()
                t.column("quarantined_at", .datetime).notNull()
                t.column("status", .text).notNull()
                t.column("completed_at", .datetime)
                t.column("error_message", .text)
            }

            try db.create(table: "audit_log", ifNotExists: true) { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("timestamp", .datetime).notNull().indexed()
                t.column("action", .text).notNull().indexed()
                t.column("batch_id", .text)
                t.column("rule_id", .text)
                t.column("target_path", .text).notNull()
                t.column("bytes_affected", .integer).notNull()
                t.column("status", .text).notNull()
                t.column("detail", .text)
            }
        }

        try migrator.migrate(pool)
    }

    // MARK: - Directory Rollups

    public func saveDirectoryRollups(from arena: ScanArena, maxDepth: Int = 3) async throws {
        var records: [DirectoryRollupRecord] = []
        let now = Date()

        func walk(nodeIdx: UInt32, depth: Int) {
            let node = arena.nodes[Int(nodeIdx)]
            guard node.isDirectory else { return }
            records.append(
                DirectoryRollupRecord(
                    path: arena.path(of: nodeIdx),
                    physicalBytes: node.physicalBytes,
                    logicalBytes: node.logicalBytes,
                    fileCount: Int(node.subtreeFileCount),
                    dirCount: Int(node.subtreeDirCount),
                    mtimeSec: node.mtimeSec,
                    updatedAt: now
                )
            )
            if depth < maxDepth {
                arena.forEachChild(of: nodeIdx) { childIdx in
                    if arena.nodes[Int(childIdx)].isDirectory {
                        walk(nodeIdx: childIdx, depth: depth + 1)
                    }
                }
            }
        }

        if arena.nodeCount > 0 {
            walk(nodeIdx: 0, depth: 0)
        }

        let snapshot = records
        try await dbPool.write { db in
            for record in snapshot {
                try record.save(db)
            }
        }
    }

    public func fetchDirectoryRollups(prefix: String? = nil, limit: Int = 500) async throws -> [DirectoryRollupRecord] {
        try await dbPool.read { db in
            if let prefix {
                return try DirectoryRollupRecord
                    .filter(Column("path").like("\(prefix)%"))
                    .order(Column("physical_bytes").desc)
                    .limit(limit)
                    .fetchAll(db)
            }
            return try DirectoryRollupRecord
                .order(Column("physical_bytes").desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    // MARK: - Quarantine Persistence

    public func insertQuarantineBatch(
        _ batch: QuarantineBatchRecord,
        items: [QuarantineItemRecord]
    ) async throws {
        try await dbPool.write { db in
            try batch.insert(db)
            for item in items {
                try item.insert(db)
            }
        }
    }

    public func fetchQuarantineBatches(status: QuarantineBatchStatus? = nil) async throws -> [QuarantineBatchRecord] {
        try await dbPool.read { db in
            var req = QuarantineBatchRecord.order(Column("created_at").desc)
            if let status {
                req = req.filter(Column("status") == status.rawValue)
            }
            return try req.fetchAll(db)
        }
    }

    public func fetchQuarantineBatch(id batchID: String) async throws -> QuarantineBatchRecord? {
        try await dbPool.read { db in
            try QuarantineBatchRecord.fetchOne(db, key: batchID)
        }
    }

    public func fetchQuarantineItems(batchID: String) async throws -> [QuarantineItemRecord] {
        try await dbPool.read { db in
            try QuarantineItemRecord
                .filter(Column("batch_id") == batchID)
                .order(Column("physical_bytes").desc)
                .fetchAll(db)
        }
    }

    public func updateQuarantineItem(
        itemID: String,
        status: QuarantineItemStatus,
        completedAt: Date = Date(),
        errorMessage: String? = nil
    ) async throws {
        try await dbPool.write { db in
            try db.execute(
                sql: """
                UPDATE quarantine_items
                SET status = ?, completed_at = ?, error_message = ?
                WHERE item_id = ?
                """,
                arguments: [status.rawValue, completedAt, errorMessage, itemID]
            )
        }
    }

    public func updateQuarantineBatchStatus(batchID: String, status: QuarantineBatchStatus) async throws {
        try await dbPool.write { db in
            try db.execute(
                sql: "UPDATE quarantine_batches SET status = ? WHERE batch_id = ?",
                arguments: [status.rawValue, batchID]
            )
        }
    }

    // MARK: - Immutable Append-Only Audit Log

    public func appendAuditLog(_ entry: AuditLogEntry) async throws {
        try await dbPool.write { db in
            var mutable = entry
            try mutable.insert(db)
        }
    }

    public func fetchAuditLog(query: String? = nil, limit: Int = 250) async throws -> [AuditLogEntry] {
        try await dbPool.read { db in
            if let query, !query.isEmpty {
                let pattern = "%\(query)%"
                return try AuditLogEntry
                    .filter(
                        Column("target_path").like(pattern) ||
                        Column("action").like(pattern) ||
                        Column("rule_id").like(pattern) ||
                        Column("detail").like(pattern)
                    )
                    .order(Column("id").desc)
                    .limit(limit)
                    .fetchAll(db)
            }
            return try AuditLogEntry
                .order(Column("id").desc)
                .limit(limit)
                .fetchAll(db)
        }
    }

    // MARK: - Health / Diagnostics

    public func healthReport() async throws -> StoreHealthReport {
        try await dbPool.read { db in
            let journalMode = try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? "unknown"
            let integrity = try String.fetchOne(db, sql: "PRAGMA quick_check(1)") ?? "error"
            let auditCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM audit_log") ?? 0
            let activeBatches = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM quarantine_batches WHERE status = ?",
                arguments: [QuarantineBatchStatus.active.rawValue]
            ) ?? 0
            let rollupCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM directory_rollups") ?? 0
            return StoreHealthReport(
                databasePath: self.databasePath,
                journalMode: journalMode,
                integrityOK: integrity.lowercased() == "ok",
                auditLogCount: auditCount,
                activeQuarantineBatchCount: activeBatches,
                directoryRollupCount: rollupCount
            )
        }
    }
}
