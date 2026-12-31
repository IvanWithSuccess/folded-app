import Foundation
import GRDB

public final class DatabaseManager: Sendable {
    public let dbPool: DatabasePool

    public init(path: String) throws {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(15.0)
        config.prepareDatabase { db in
            if !db.configuration.readonly {
                try db.execute(sql: "PRAGMA synchronous = NORMAL")
            }
        }
        self.dbPool = try DatabasePool(path: path, configuration: config)
        try Self.migrator.migrate(dbPool)
    }

    public convenience init(url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try self.init(path: url.path)
    }

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_initial_mono_account") { db in
            try db.execute(sql: """
                CREATE TABLE folders (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    parent_id TEXT REFERENCES folders(id) ON DELETE CASCADE,
                    is_starred INTEGER NOT NULL DEFAULT 0,
                    deleted_at INTEGER,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL,
                    change_seq INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX idx_folders_parent ON folders(parent_id, deleted_at);
                CREATE INDEX idx_folders_seq ON folders(change_seq);

                CREATE TABLE files (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    mime_type TEXT,
                    size INTEGER NOT NULL,
                    chunk_size INTEGER NOT NULL,
                    sha256 TEXT,
                    folder_id TEXT REFERENCES folders(id) ON DELETE SET NULL,
                    storage_chat_id INTEGER NOT NULL,
                    is_encrypted INTEGER NOT NULL DEFAULT 0,
                    encryption_version INTEGER NOT NULL DEFAULT 0,
                    file_salt_hex TEXT,
                    is_external INTEGER NOT NULL DEFAULT 0,
                    is_starred INTEGER NOT NULL DEFAULT 0,
                    is_current_version INTEGER NOT NULL DEFAULT 1,
                    version_of TEXT,
                    version_number INTEGER NOT NULL DEFAULT 1,
                    deleted_at INTEGER,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL,
                    change_seq INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX idx_files_folder ON files(folder_id, deleted_at, is_current_version);
                CREATE INDEX idx_files_version ON files(version_of, version_number);
                CREATE INDEX idx_files_seq ON files(change_seq);
                CREATE INDEX idx_files_updated ON files(updated_at DESC);

                CREATE TABLE chunks (
                    file_id TEXT NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                    chunk_id TEXT NOT NULL,
                    chat_id INTEGER NOT NULL,
                    message_id INTEGER NOT NULL,
                    td_file_id TEXT,
                    part_index INTEGER NOT NULL,
                    plain_size INTEGER NOT NULL,
                    stored_size INTEGER NOT NULL,
                    sha256 TEXT,
                    PRIMARY KEY (file_id, part_index)
                );

                CREATE TABLE notes (
                    id TEXT PRIMARY KEY,
                    chat_id INTEGER NOT NULL,
                    message_id INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    content TEXT NOT NULL,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                );

                CREATE TABLE note_attachments (
                    note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
                    file_id TEXT NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                    PRIMARY KEY (note_id, file_id)
                );

                CREATE TABLE mirror_rules (
                    id TEXT PRIMARY KEY,
                    local_path TEXT NOT NULL UNIQUE,
                    remote_folder_id TEXT NOT NULL REFERENCES folders(id) ON DELETE CASCADE,
                    keep_history INTEGER NOT NULL DEFAULT 1,
                    ignore_patterns TEXT NOT NULL DEFAULT '.DS_Store,.git,node_modules,*.tmp,*.swp',
                    enabled INTEGER NOT NULL DEFAULT 1,
                    last_sync_at INTEGER
                );

                CREATE TABLE file_cache (
                    file_id TEXT PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE,
                    path_on_disk TEXT NOT NULL,
                    size_bytes INTEGER NOT NULL,
                    last_accessed_at INTEGER NOT NULL
                );
                CREATE INDEX idx_file_cache_lru ON file_cache(last_accessed_at ASC);

                CREATE TABLE activity_log (
                    id TEXT PRIMARY KEY,
                    item_id TEXT NOT NULL,
                    item_name TEXT NOT NULL,
                    item_type TEXT NOT NULL,
                    action_type TEXT NOT NULL,
                    details TEXT,
                    timestamp INTEGER NOT NULL
                );
                CREATE INDEX idx_activity_item ON activity_log(item_id, timestamp DESC);

                CREATE TABLE sync_state (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );

                CREATE TABLE settings (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );

                CREATE VIRTUAL TABLE search_fts USING fts5(
                    entity_id UNINDEXED,
                    entity_type UNINDEXED,
                    title,
                    body,
                    tokenize = 'unicode61'
                );
                """)
        }

        migrator.registerMigration("v2_ipc_jobs") { db in
            try db.execute(sql: """
                CREATE TABLE ipc_jobs (
                    id TEXT PRIMARY KEY,
                    request_json TEXT NOT NULL,
                    status TEXT NOT NULL DEFAULT 'pending',
                    progress_done INTEGER NOT NULL DEFAULT 0,
                    progress_total INTEGER NOT NULL DEFAULT 0,
                    response_json TEXT,
                    error_message TEXT,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                );
                CREATE INDEX idx_ipc_jobs_status ON ipc_jobs(status, created_at ASC);
                """)
        }

        migrator.registerMigration("v3_cleanup_external_chunks") { db in
            // GRDB disables foreign_keys during migrations and runs foreign_key_check afterward,
            // so child tables MUST be cleaned explicitly before deleting from `files`.
            let junkPredicate = """
                is_external = 1
                AND (name LIKE 'FOLDED_%' OR name LIKE 'FOLDED-%' OR name LIKE 'commit-%' OR name LIKE 'folded_manifest%')
                """
            try db.execute(sql: "DELETE FROM chunks WHERE file_id IN (SELECT id FROM files WHERE \(junkPredicate))")
            try db.execute(sql: "DELETE FROM file_cache WHERE file_id IN (SELECT id FROM files WHERE \(junkPredicate))")
            try db.execute(sql: "DELETE FROM note_attachments WHERE file_id IN (SELECT id FROM files WHERE \(junkPredicate))")
            try db.execute(sql: "DELETE FROM search_fts WHERE entity_id IN (SELECT id FROM files WHERE \(junkPredicate))")
            try db.execute(sql: "DELETE FROM files WHERE \(junkPredicate)")
        }

        migrator.registerMigration("v4_notes_pinned") { db in
            try db.execute(sql: "ALTER TABLE notes ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0")
        }

        migrator.registerMigration("v5_mirror_two_way") { db in
            try db.execute(sql: "ALTER TABLE mirror_rules ADD COLUMN sync_mode TEXT NOT NULL DEFAULT 'twoWay'")
            try db.execute(sql: """
                CREATE TABLE mirror_file_state (
                    rule_id TEXT NOT NULL REFERENCES mirror_rules(id) ON DELETE CASCADE,
                    rel_path TEXT NOT NULL,
                    last_sha256 TEXT,
                    last_file_id TEXT,
                    last_synced_at INTEGER NOT NULL,
                    PRIMARY KEY (rule_id, rel_path)
                );
                CREATE INDEX idx_mirror_file_state_rule ON mirror_file_state(rule_id);
                """)
        }

        migrator.registerMigration("v6_mirror_stat_cache") { db in
            try db.execute(sql: "ALTER TABLE mirror_file_state ADD COLUMN last_local_size INTEGER")
            try db.execute(sql: "ALTER TABLE mirror_file_state ADD COLUMN last_local_mtime REAL")
        }

        migrator.registerMigration("v7_deletion_tombstones") { db in
            try db.execute(sql: """
                CREATE TABLE deletion_tombstones (
                    entity_id TEXT NOT NULL,
                    entity_type TEXT NOT NULL,
                    storage_chat_id INTEGER NOT NULL DEFAULT 0,
                    deleted_at INTEGER NOT NULL,
                    change_seq INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (entity_id, entity_type)
                );
                CREATE INDEX idx_tombstones_seq ON deletion_tombstones(change_seq);
                CREATE INDEX idx_tombstones_chat ON deletion_tombstones(storage_chat_id, deleted_at);
                """)
        }

        migrator.registerMigration("v8_maintenance_jobs") { db in
            try db.execute(sql: """
                CREATE TABLE maintenance_jobs (
                    id TEXT PRIMARY KEY,
                    operation TEXT NOT NULL,
                    status TEXT NOT NULL,
                    options_json TEXT NOT NULL,
                    storage_chat_id INTEGER NOT NULL,
                    total_files INTEGER NOT NULL DEFAULT 0,
                    total_bytes INTEGER NOT NULL DEFAULT 0,
                    completed_files INTEGER NOT NULL DEFAULT 0,
                    completed_bytes INTEGER NOT NULL DEFAULT 0,
                    skipped_files INTEGER NOT NULL DEFAULT 0,
                    failed_files INTEGER NOT NULL DEFAULT 0,
                    was_interrupted INTEGER NOT NULL DEFAULT 0,
                    last_error TEXT,
                    created_at INTEGER NOT NULL,
                    updated_at INTEGER NOT NULL
                );
                CREATE TABLE maintenance_job_items (
                    job_id TEXT NOT NULL REFERENCES maintenance_jobs(id) ON DELETE CASCADE,
                    file_id TEXT NOT NULL,
                    file_name TEXT NOT NULL,
                    file_size INTEGER NOT NULL,
                    status TEXT NOT NULL DEFAULT 'pending',
                    error_message TEXT,
                    updated_at INTEGER NOT NULL,
                    PRIMARY KEY (job_id, file_id)
                );
                CREATE INDEX idx_maint_items_status ON maintenance_job_items(job_id, status);
                CREATE TABLE maintenance_pending_deletes (
                    job_id TEXT NOT NULL REFERENCES maintenance_jobs(id) ON DELETE CASCADE,
                    chat_id INTEGER NOT NULL,
                    message_id INTEGER NOT NULL,
                    is_external INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (job_id, chat_id, message_id)
                );
                """)
        }

        return migrator
    }

    // MARK: - Change Sequence (for FileProvider SyncAnchor)

    private static func allocateChangeSeq(_ db: Database) throws -> Int64 {
        let current = try Int64.fetchOne(
            db,
            sql: "SELECT CAST(value AS INTEGER) FROM sync_state WHERE key = 'change_seq'"
        ) ?? 0
        let next = current + 1
        try db.execute(
            sql: "INSERT INTO sync_state (key, value) VALUES ('change_seq', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            arguments: [String(next)]
        )
        return next
    }

    public func currentChangeSequence() throws -> Int64 {
        try dbPool.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT CAST(value AS INTEGER) FROM sync_state WHERE key = 'change_seq'"
            ) ?? 0
        }
    }

    // MARK: - Folders

    @discardableResult
    public func saveFolder(_ folder: FolderRecord) throws -> FolderRecord {
        try dbPool.write { db in
            var record = folder
            record.updatedAt = Int64(Date().timeIntervalSince1970)
            record.changeSeq = try Self.allocateChangeSeq(db)
            try record.save(db)
            try Self.upsertFTS(db, entityID: record.id, entityType: "folder", title: record.name, body: "")
            return record
        }
    }

    public func fetchFolder(id: String) throws -> FolderRecord? {
        try dbPool.read { db in
            try FolderRecord.fetchOne(db, key: id)
        }
    }

    public func listFolders(parentID: String?, includeDeleted: Bool = false) throws -> [FolderRecord] {
        try dbPool.read { db in
            if let parentID {
                let sql = includeDeleted
                    ? "SELECT * FROM folders WHERE parent_id = ? ORDER BY name COLLATE NOCASE ASC"
                    : "SELECT * FROM folders WHERE parent_id = ? AND deleted_at IS NULL ORDER BY name COLLATE NOCASE ASC"
                return try FolderRecord.fetchAll(db, sql: sql, arguments: [parentID])
            } else {
                let sql = includeDeleted
                    ? "SELECT * FROM folders WHERE parent_id IS NULL ORDER BY name COLLATE NOCASE ASC"
                    : "SELECT * FROM folders WHERE parent_id IS NULL AND deleted_at IS NULL ORDER BY name COLLATE NOCASE ASC"
                return try FolderRecord.fetchAll(db, sql: sql)
            }
        }
    }

    public func listAllActiveFolders() throws -> [FolderRecord] {
        try dbPool.read { db in
            try FolderRecord.fetchAll(
                db,
                sql: "SELECT * FROM folders WHERE deleted_at IS NULL ORDER BY name COLLATE NOCASE ASC"
            )
        }
    }

    public func folderPath(for folderID: String) throws -> [FolderRecord] {
        try dbPool.read { db in
            var chain: [FolderRecord] = []
            var currentID: String? = folderID
            var visited = Set<String>()
            while let id = currentID, !visited.contains(id) {
                visited.insert(id)
                guard let folder = try FolderRecord.fetchOne(db, key: id) else { break }
                chain.append(folder)
                currentID = folder.parentID
            }
            return chain.reversed()
        }
    }

    public func renameFolder(id: String, newName: String) throws -> FolderRecord? {
        try dbPool.write { db in
            guard var folder = try FolderRecord.fetchOne(db, key: id) else { return nil }
            let oldName = folder.name
            folder.name = newName
            folder.updatedAt = Int64(Date().timeIntervalSince1970)
            folder.changeSeq = try Self.allocateChangeSeq(db)
            try folder.update(db)
            try Self.upsertFTS(db, entityID: folder.id, entityType: "folder", title: newName, body: "")
            try Self.logActivity(db, itemID: id, itemName: newName, itemType: "FOLDER", actionType: "RENAME", details: "\(oldName) -> \(newName)")
            return folder
        }
    }

    public func moveFolder(id: String, newParentID: String?) throws -> FolderRecord? {
        try dbPool.write { db in
            guard var folder = try FolderRecord.fetchOne(db, key: id) else { return nil }
            // Prevent cycles: a folder cannot be moved into itself or any of its descendants
            if let newParentID {
                var cursor: String? = newParentID
                var visited = Set<String>()
                while let cid = cursor, !visited.contains(cid) {
                    if cid == id { return nil }
                    visited.insert(cid)
                    cursor = try FolderRecord.fetchOne(db, key: cid)?.parentID
                }
            }
            folder.parentID = newParentID
            folder.updatedAt = Int64(Date().timeIntervalSince1970)
            folder.changeSeq = try Self.allocateChangeSeq(db)
            try folder.update(db)
            try Self.logActivity(db, itemID: id, itemName: folder.name, itemType: "FOLDER", actionType: "MOVE", details: newParentID ?? "root")
            return folder
        }
    }

    public func toggleFolderStarred(id: String) throws -> Bool {
        try dbPool.write { db in
            guard var folder = try FolderRecord.fetchOne(db, key: id) else { return false }
            folder.isStarred.toggle()
            folder.updatedAt = Int64(Date().timeIntervalSince1970)
            folder.changeSeq = try Self.allocateChangeSeq(db)
            try folder.update(db)
            return folder.isStarred
        }
    }

    /// Recursively soft-deletes a folder, all descendant subfolders, and all files inside them,
    /// removing them from FTS5 search so trashed children never leak into Recents/Media/Search.
    public func softDeleteFolder(id: String) throws {
        try dbPool.write { db in
            let now = Int64(Date().timeIntervalSince1970)
            let seq = try Self.allocateChangeSeq(db)

            let folderIDs = try String.fetchAll(
                db,
                sql: """
                    WITH RECURSIVE sub(id) AS (
                        SELECT ?
                        UNION ALL
                        SELECT f.id FROM folders f JOIN sub s ON f.parent_id = s.id
                    )
                    SELECT id FROM sub
                    """,
                arguments: [id]
            )
            guard !folderIDs.isEmpty else { return }

            for fid in folderIDs {
                try db.execute(
                    sql: "UPDATE folders SET deleted_at = ?, updated_at = ?, change_seq = ? WHERE id = ? AND deleted_at IS NULL",
                    arguments: [now, now, seq, fid]
                )
                try Self.removeFTS(db, entityID: fid, entityType: "folder")

                let childFileIDs = try String.fetchAll(
                    db,
                    sql: "SELECT id FROM files WHERE folder_id = ? AND deleted_at IS NULL",
                    arguments: [fid]
                )
                for fileID in childFileIDs {
                    try db.execute(
                        sql: "UPDATE files SET deleted_at = ?, updated_at = ?, change_seq = ? WHERE id = ?",
                        arguments: [now, now, seq, fileID]
                    )
                    try Self.removeFTS(db, entityID: fileID, entityType: "file")
                }
            }
        }
    }

    /// Recursively restores a trashed folder, all descendant subfolders, and all files inside them.
    /// If the folder's original parent was deleted, promotes it cleanly to root.
    public func restoreFolder(id: String) throws {
        try dbPool.write { db in
            guard let rootFolder = try FolderRecord.fetchOne(db, key: id) else { return }
            let now = Int64(Date().timeIntervalSince1970)
            let seq = try Self.allocateChangeSeq(db)

            // If parent no longer exists or is still trashed, restore this folder to root
            if let parentID = rootFolder.parentID {
                let parent = try FolderRecord.fetchOne(db, key: parentID)
                if parent == nil || parent?.deletedAt != nil {
                    try db.execute(
                        sql: "UPDATE folders SET parent_id = NULL WHERE id = ?",
                        arguments: [id]
                    )
                }
            }

            let folderIDs = try String.fetchAll(
                db,
                sql: """
                    WITH RECURSIVE sub(id) AS (
                        SELECT ?
                        UNION ALL
                        SELECT f.id FROM folders f JOIN sub s ON f.parent_id = s.id
                    )
                    SELECT id FROM sub
                    """,
                arguments: [id]
            )

            for fid in folderIDs {
                try db.execute(
                    sql: "UPDATE folders SET deleted_at = NULL, updated_at = ?, change_seq = ? WHERE id = ?",
                    arguments: [now, seq, fid]
                )
                if let f = try FolderRecord.fetchOne(db, key: fid) {
                    try Self.upsertFTS(db, entityID: f.id, entityType: "folder", title: f.name, body: "")
                }

                let childFiles = try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE folder_id = ?",
                    arguments: [fid]
                )
                for cf in childFiles {
                    try db.execute(
                        sql: "UPDATE files SET deleted_at = NULL, updated_at = ?, change_seq = ? WHERE id = ?",
                        arguments: [now, seq, cf.id]
                    )
                    if cf.isCurrentVersion {
                        try Self.upsertFTS(db, entityID: cf.id, entityType: "file", title: cf.name, body: "")
                    }
                }
            }
        }
    }

    /// Recursively permanently deletes a folder, its descendant subfolders, and all files/versions inside them.
    /// Returns the deleted file IDs (for local cache eviction) and unreferenced Telegram chunks (for remote cleanup).
    @discardableResult
    public func permanentlyDeleteFolder(id: String) throws -> (deletedFileIDs: [String], unreferencedChunks: [ChunkRecord]) {
        try dbPool.write { db in
            let folderIDs = try String.fetchAll(
                db,
                sql: """
                    WITH RECURSIVE sub(id) AS (
                        SELECT ?
                        UNION ALL
                        SELECT f.id FROM folders f JOIN sub s ON f.parent_id = s.id
                    )
                    SELECT id FROM sub
                    """,
                arguments: [id]
            )

            var deletedFileIDs: [String] = []
            var candidateChunks: [ChunkRecord] = []
            let now = Int64(Date().timeIntervalSince1970)
            let seq = try Self.allocateChangeSeq(db)

            for fid in folderIDs {
                let filesInFolder = try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE folder_id = ?",
                    arguments: [fid]
                )
                for file in filesInFolder {
                    let rootID = file.versionOf ?? file.id
                    let verRows = try FileRecord.fetchAll(
                        db,
                        sql: "SELECT * FROM files WHERE id = ? OR version_of = ?",
                        arguments: [rootID, rootID]
                    )
                    for row in verRows {
                        let chunks = try ChunkRecord.fetchAll(db, sql: "SELECT * FROM chunks WHERE file_id = ?", arguments: [row.id])
                        candidateChunks.append(contentsOf: chunks)
                        try Self.removeFTS(db, entityID: row.id, entityType: "file")
                        deletedFileIDs.append(row.id)
                        let ts = FoldedDeletionTombstone(
                            entityID: row.id,
                            entityType: "file",
                            storageChatID: row.storageChatID,
                            deletedAt: now,
                            changeSeq: seq
                        )
                        try ts.save(db)
                    }
                    // Ensure canonical rootID tombstone is also recorded even if v1 row was missing
                    let rootTS = FoldedDeletionTombstone(
                        entityID: rootID,
                        entityType: "file",
                        storageChatID: file.storageChatID,
                        deletedAt: now,
                        changeSeq: seq
                    )
                    try rootTS.save(db)
                    try db.execute(
                        sql: "DELETE FROM files WHERE id = ? OR version_of = ?",
                        arguments: [rootID, rootID]
                    )
                }
                try Self.removeFTS(db, entityID: fid, entityType: "folder")
                let folderTS = FoldedDeletionTombstone(
                    entityID: fid,
                    entityType: "folder",
                    storageChatID: 0,
                    deletedAt: now,
                    changeSeq: seq
                )
                try folderTS.save(db)
            }

            try db.execute(sql: "DELETE FROM folders WHERE id = ?", arguments: [id])

            // Only return Telegram chunks no longer referenced by any remaining duplicated file
            var unreferenced: [ChunkRecord] = []
            var seenMsgKeys = Set<String>()
            for chunk in candidateChunks {
                let key = "\(chunk.chatID):\(chunk.messageID)"
                guard !seenMsgKeys.contains(key) else { continue }
                seenMsgKeys.insert(key)
                let remaining = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM chunks WHERE chat_id = ? AND message_id = ?",
                    arguments: [chunk.chatID, chunk.messageID]
                ) ?? 0
                if remaining == 0 {
                    unreferenced.append(chunk)
                }
            }
            return (deletedFileIDs, unreferenced)
        }
    }

    // MARK: - Files & Chunks

    @discardableResult
    public func saveFile(_ file: FileRecord, chunks: [ChunkRecord], ocrText: String? = nil) throws -> FileRecord {
        try dbPool.write { db in
            var record = file
            record.updatedAt = Int64(Date().timeIntervalSince1970)
            record.changeSeq = try Self.allocateChangeSeq(db)
            try record.save(db)

            try db.execute(sql: "DELETE FROM chunks WHERE file_id = ?", arguments: [record.id])
            for chunk in chunks {
                try chunk.insert(db)
            }

            if record.isCurrentVersion && record.deletedAt == nil {
                try Self.upsertFTS(db, entityID: record.id, entityType: "file", title: record.name, body: ocrText ?? "")
            }

            try Self.logActivity(db, itemID: record.id, itemName: record.name, itemType: "FILE", actionType: "UPLOAD", details: "v\(record.versionNumber), \(record.size) bytes")
            return record
        }
    }

    /// Creates a new version of an existing file (marking previous current version as historical).
    @discardableResult
    public func saveNewFileVersion(existingFileID: String, newFile: FileRecord, chunks: [ChunkRecord]) throws -> FileRecord {
        try dbPool.write { db in
            guard let existing = try FileRecord.fetchOne(db, key: existingFileID) else {
                var record = newFile
                record.updatedAt = Int64(Date().timeIntervalSince1970)
                record.changeSeq = try Self.allocateChangeSeq(db)
                try record.save(db)
                for chunk in chunks { try chunk.insert(db) }
                try Self.upsertFTS(db, entityID: record.id, entityType: "file", title: record.name, body: "")
                return record
            }

            let rootVersionID = existing.versionOf ?? existing.id
            let maxVer = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(version_number), 1) FROM files WHERE id = ? OR version_of = ?",
                arguments: [rootVersionID, rootVersionID]
            ) ?? existing.versionNumber

            let now = Int64(Date().timeIntervalSince1970)
            let seq = try Self.allocateChangeSeq(db)

            try db.execute(
                sql: "UPDATE files SET is_current_version = 0, updated_at = ?, change_seq = ? WHERE id = ? OR version_of = ?",
                arguments: [now, seq, rootVersionID, rootVersionID]
            )
            try Self.removeFTS(db, entityID: existing.id, entityType: "file")

            var updated = newFile
            updated.versionOf = rootVersionID
            updated.versionNumber = maxVer + 1
            updated.isCurrentVersion = true
            updated.updatedAt = now
            updated.changeSeq = try Self.allocateChangeSeq(db)
            try updated.save(db)

            for chunk in chunks {
                try chunk.insert(db)
            }

            try Self.upsertFTS(db, entityID: updated.id, entityType: "file", title: updated.name, body: "")
            try Self.logActivity(db, itemID: updated.id, itemName: updated.name, itemType: "FILE", actionType: "VERSION", details: "v\(updated.versionNumber)")
            return updated
        }
    }

    private static func resolveCurrentVersionFile(_ db: Database, idOrRootID: String) throws -> FileRecord? {
        if let exact = try FileRecord.fetchOne(db, key: idOrRootID), exact.isCurrentVersion {
            return exact
        }
        let found = try FileRecord.fetchOne(db, key: idOrRootID)
        let rootID = found?.versionOf ?? idOrRootID
        if let current = try FileRecord.fetchOne(
            db,
            sql: "SELECT * FROM files WHERE (id = ? OR version_of = ?) AND is_current_version = 1 LIMIT 1",
            arguments: [rootID, rootID]
        ) {
            return current
        }
        return found
    }

    public func fetchFile(id: String) throws -> FileRecord? {
        try dbPool.read { db in
            try FileRecord.fetchOne(db, key: id)
        }
    }

    /// Resolves the active `is_current_version = 1` row for either a specific version ID or canonical root ID (`versionOf ?? id`).
    public func fetchCurrentVersionFile(idOrRootID: String) throws -> FileRecord? {
        try dbPool.read { db in
            try Self.resolveCurrentVersionFile(db, idOrRootID: idOrRootID)
        }
    }

    public func fetchChunks(fileID: String) throws -> [ChunkRecord] {
        try dbPool.read { db in
            try ChunkRecord.fetchAll(
                db,
                sql: "SELECT * FROM chunks WHERE file_id = ? ORDER BY part_index ASC",
                arguments: [fileID]
            )
        }
    }

    /// Looks up an existing unencrypted file's verified Telegram chunks matching `(sha256, size, storageChatID)`
    /// so local mirror renames/moves/duplicates reuse existing cloud chunks in <1ms without re-uploading bytes!
    /// (Never used for E2EE files because E2EE AAD binds chunks cryptographically to their specific `fileID`.)
    public func findReusableUnencryptedChunks(sha256: String, size: Int64, storageChatID: Int64) throws -> [ChunkRecord]? {
        guard !sha256.isEmpty, size > 0, storageChatID != 0 else { return nil }
        return try dbPool.read { db in
            guard let donor = try FileRecord.fetchOne(
                db,
                sql: """
                    SELECT * FROM files
                    WHERE sha256 = ? AND size = ? AND storage_chat_id = ? AND is_encrypted = 0 AND is_external = 0
                    LIMIT 1
                    """,
                arguments: [sha256, size, storageChatID]
            ) else {
                return nil
            }
            let chunks = try ChunkRecord.fetchAll(
                db,
                sql: "SELECT * FROM chunks WHERE file_id = ? ORDER BY part_index ASC",
                arguments: [donor.id]
            )
            guard !chunks.isEmpty else { return nil }
            let totalPlain = chunks.reduce(Int64(0)) { $0 + $1.plainSize }
            let contiguous = chunks.enumerated().allSatisfy { $0.offset == $0.element.partIndex && $0.element.messageID != 0 }
            guard totalPlain == size && contiguous else { return nil }
            return chunks
        }
    }

    public func findCurrentFile(name: String, folderID: String?) throws -> FileRecord? {
        try dbPool.read { db in
            let candidates: [FileRecord]
            if let folderID {
                candidates = try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE folder_id = ? AND is_current_version = 1 AND deleted_at IS NULL",
                    arguments: [folderID]
                )
            } else {
                candidates = try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE folder_id IS NULL AND is_current_version = 1 AND deleted_at IS NULL"
                )
            }
            if let exact = candidates.first(where: { $0.name == name }) {
                return exact
            }
            // Case-insensitive APFS fallback (handles both ASCII and non-ASCII/Cyrillic filenames!)
            return candidates.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
        }
    }

    public func listFiles(folderID: String?) throws -> [FileRecord] {
        try dbPool.read { db in
            if let folderID {
                return try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE folder_id = ? AND is_current_version = 1 AND deleted_at IS NULL ORDER BY name COLLATE NOCASE ASC",
                    arguments: [folderID]
                )
            } else {
                return try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE folder_id IS NULL AND is_current_version = 1 AND deleted_at IS NULL ORDER BY name COLLATE NOCASE ASC"
                )
            }
        }
    }

    public func listFiles(category: FileCategory, limit: Int = 200, offset: Int = 0) throws -> [FileRecord] {
        try dbPool.read { db in
            let safeOffset = max(0, offset)
            switch category {
            case .all:
                return try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE is_current_version = 1 AND deleted_at IS NULL ORDER BY updated_at DESC, id ASC LIMIT ? OFFSET ?",
                    arguments: [limit, safeOffset]
                )
            case .recent:
                return try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE is_current_version = 1 AND deleted_at IS NULL ORDER BY updated_at DESC, id ASC LIMIT ? OFFSET ?",
                    arguments: [min(limit, 50), safeOffset]
                )
            case .media:
                return try FileRecord.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM files
                        WHERE is_current_version = 1 AND deleted_at IS NULL
                          AND (mime_type LIKE 'image/%' OR mime_type LIKE 'video/%' OR mime_type LIKE 'audio/%')
                        ORDER BY updated_at DESC, id ASC LIMIT ? OFFSET ?
                        """,
                    arguments: [limit, safeOffset]
                )
            case .documents:
                return try FileRecord.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM files
                        WHERE is_current_version = 1 AND deleted_at IS NULL
                          AND (mime_type LIKE 'application/pdf%' OR mime_type LIKE 'text/%'
                               OR mime_type LIKE 'application/vnd.%' OR mime_type LIKE 'application/msword%')
                        ORDER BY updated_at DESC, id ASC LIMIT ? OFFSET ?
                        """,
                    arguments: [limit, safeOffset]
                )
            case .starred:
                return try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE is_current_version = 1 AND deleted_at IS NULL AND is_starred = 1 ORDER BY updated_at DESC, id ASC LIMIT ? OFFSET ?",
                    arguments: [limit, safeOffset]
                )
            case .trash:
                return try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE is_current_version = 1 AND deleted_at IS NOT NULL ORDER BY deleted_at DESC, id ASC LIMIT ? OFFSET ?",
                    arguments: [limit, safeOffset]
                )
            }
        }
    }

    public func listTrashedFolders() throws -> [FolderRecord] {
        try dbPool.read { db in
            try FolderRecord.fetchAll(
                db,
                sql: "SELECT * FROM folders WHERE deleted_at IS NOT NULL ORDER BY deleted_at DESC"
            )
        }
    }

    public func getFileVersions(fileID: String) throws -> [FileRecord] {
        try dbPool.read { db in
            guard let target = try FileRecord.fetchOne(db, key: fileID) else { return [] }
            let rootID = target.versionOf ?? target.id
            return try FileRecord.fetchAll(
                db,
                sql: "SELECT * FROM files WHERE id = ? OR version_of = ? ORDER BY version_number DESC",
                arguments: [rootID, rootID]
            )
        }
    }

    public func restoreFileVersion(versionID: String) throws -> FileRecord? {
        try dbPool.write { db in
            guard var target = try FileRecord.fetchOne(db, key: versionID) else { return nil }
            let rootID = target.versionOf ?? target.id
            let allVersionIDs = try String.fetchAll(
                db,
                sql: "SELECT id FROM files WHERE id = ? OR version_of = ?",
                arguments: [rootID, rootID]
            )
            let now = Int64(Date().timeIntervalSince1970)
            let seq1 = try Self.allocateChangeSeq(db)
            try db.execute(
                sql: "UPDATE files SET is_current_version = 0, updated_at = ?, change_seq = ? WHERE id = ? OR version_of = ?",
                arguments: [now, seq1, rootID, rootID]
            )
            for vid in allVersionIDs where vid != target.id {
                try Self.removeFTS(db, entityID: vid, entityType: "file")
            }
            target.isCurrentVersion = true
            target.deletedAt = nil
            target.updatedAt = now
            target.changeSeq = try Self.allocateChangeSeq(db)
            try target.update(db)
            try Self.upsertFTS(db, entityID: target.id, entityType: "file", title: target.name, body: "")
            try Self.logActivity(db, itemID: target.id, itemName: target.name, itemType: "FILE", actionType: "RESTORE_VERSION", details: "v\(target.versionNumber)")
            return target
        }
    }

    public func renameFile(id: String, newName: String) throws -> FileRecord? {
        try dbPool.write { db in
            guard var file = try Self.resolveCurrentVersionFile(db, idOrRootID: id) else { return nil }
            let targetID = file.id
            let oldName = file.name
            file.name = newName
            file.mimeType = FileRecord.inferMimeType(from: newName)
            file.updatedAt = Int64(Date().timeIntervalSince1970)
            file.changeSeq = try Self.allocateChangeSeq(db)
            try file.update(db)
            let existingBody = try String.fetchOne(
                db,
                sql: "SELECT body FROM search_fts WHERE entity_id = ? AND entity_type = 'file'",
                arguments: [targetID]
            ) ?? ""
            try Self.upsertFTS(db, entityID: targetID, entityType: "file", title: newName, body: existingBody)
            try Self.logActivity(db, itemID: targetID, itemName: newName, itemType: "FILE", actionType: "RENAME", details: "\(oldName) -> \(newName)")
            return file
        }
    }

    public func moveFile(id: String, newFolderID: String?) throws -> FileRecord? {
        try dbPool.write { db in
            guard var file = try Self.resolveCurrentVersionFile(db, idOrRootID: id) else { return nil }
            let rootID = file.versionOf ?? file.id
            let now = Int64(Date().timeIntervalSince1970)
            file.folderID = newFolderID
            file.updatedAt = now
            file.changeSeq = try Self.allocateChangeSeq(db)
            try file.update(db)
            // Keep historical versions in the same folder subtree so folder delete/stats stay consistent
            try db.execute(
                sql: "UPDATE files SET folder_id = ? WHERE (id = ? OR version_of = ?) AND id != ?",
                arguments: [newFolderID, rootID, rootID, file.id]
            )
            try Self.logActivity(db, itemID: file.id, itemName: file.name, itemType: "FILE", actionType: "MOVE", details: newFolderID ?? "root")
            return file
        }
    }

    public func toggleFileStarred(id: String) throws -> Bool {
        try dbPool.write { db in
            guard var file = try Self.resolveCurrentVersionFile(db, idOrRootID: id) else { return false }
            file.isStarred.toggle()
            file.updatedAt = Int64(Date().timeIntervalSince1970)
            file.changeSeq = try Self.allocateChangeSeq(db)
            try file.update(db)
            return file.isStarred
        }
    }

    public func softDeleteFile(id: String) throws {
        try dbPool.write { db in
            guard let file = try Self.resolveCurrentVersionFile(db, idOrRootID: id) else { return }
            let rootID = file.versionOf ?? file.id
            let now = Int64(Date().timeIntervalSince1970)
            let seq = try Self.allocateChangeSeq(db)
            try db.execute(
                sql: "UPDATE files SET deleted_at = ?, updated_at = ?, change_seq = ? WHERE id = ? OR version_of = ?",
                arguments: [now, now, seq, rootID, rootID]
            )
            let allIDs = try String.fetchAll(
                db,
                sql: "SELECT id FROM files WHERE id = ? OR version_of = ?",
                arguments: [rootID, rootID]
            )
            for vid in allIDs {
                try Self.removeFTS(db, entityID: vid, entityType: "file")
            }
        }
    }

    public func restoreDeletedFile(id: String) throws {
        try dbPool.write { db in
            guard var file = try Self.resolveCurrentVersionFile(db, idOrRootID: id) else { return }
            let rootID = file.versionOf ?? file.id
            // If parent folder no longer exists or is still in Trash, promote file cleanly to root
            if let folderID = file.folderID {
                let parent = try FolderRecord.fetchOne(db, key: folderID)
                if parent == nil || parent?.deletedAt != nil {
                    file.folderID = nil
                }
            }
            let now = Int64(Date().timeIntervalSince1970)
            let seq = try Self.allocateChangeSeq(db)
            file.deletedAt = nil
            file.updatedAt = now
            file.changeSeq = seq
            try file.update(db)
            try db.execute(
                sql: "UPDATE files SET deleted_at = NULL, folder_id = ?, updated_at = ? WHERE (id = ? OR version_of = ?) AND id != ?",
                arguments: [file.folderID, now, rootID, rootID, file.id]
            )
            if file.isCurrentVersion {
                try Self.upsertFTS(db, entityID: file.id, entityType: "file", title: file.name, body: "")
            }
        }
    }

    public func permanentlyDeleteFileWithVersions(id: String) throws -> [ChunkRecord] {
        try dbPool.write { db in
            guard let target = try Self.resolveCurrentVersionFile(db, idOrRootID: id) else { return [] }
            let rootID = target.versionOf ?? target.id
            let fileRows = try FileRecord.fetchAll(
                db,
                sql: "SELECT * FROM files WHERE id = ? OR version_of = ?",
                arguments: [rootID, rootID]
            )
            let now = Int64(Date().timeIntervalSince1970)
            let seq = try Self.allocateChangeSeq(db)
            var allChunks: [ChunkRecord] = []
            for row in fileRows {
                let chunks = try ChunkRecord.fetchAll(db, sql: "SELECT * FROM chunks WHERE file_id = ?", arguments: [row.id])
                allChunks.append(contentsOf: chunks)
                try Self.removeFTS(db, entityID: row.id, entityType: "file")
                let ts = FoldedDeletionTombstone(
                    entityID: row.id,
                    entityType: "file",
                    storageChatID: row.storageChatID,
                    deletedAt: now,
                    changeSeq: seq
                )
                try ts.save(db)
            }
            let rootTS = FoldedDeletionTombstone(
                entityID: rootID,
                entityType: "file",
                storageChatID: target.storageChatID,
                deletedAt: now,
                changeSeq: seq
            )
            try rootTS.save(db)

            try db.execute(
                sql: "DELETE FROM files WHERE id = ? OR version_of = ?",
                arguments: [rootID, rootID]
            )
            // Only return Telegram chunks that are no longer referenced by any duplicated/remaining file
            var unreferenced: [ChunkRecord] = []
            var seenKeys = Set<String>()
            for chunk in allChunks {
                let key = "\(chunk.chatID):\(chunk.messageID)"
                guard seenKeys.insert(key).inserted else { continue }
                let remaining = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM chunks WHERE chat_id = ? AND message_id = ?",
                    arguments: [chunk.chatID, chunk.messageID]
                ) ?? 0
                if remaining == 0 {
                    unreferenced.append(chunk)
                }
            }
            return unreferenced
        }
    }

    public func duplicateFile(id: String, intoFolderID targetFolderID: String?) throws -> FileRecord? {
        try dbPool.write { db in
            guard let source = try Self.resolveCurrentVersionFile(db, idOrRootID: id) else { return nil }
            let sourceChunks = try ChunkRecord.fetchAll(
                db,
                sql: "SELECT * FROM chunks WHERE file_id = ? ORDER BY part_index ASC",
                arguments: [source.id]
            )
            let uniqueName = try Self.makeUniqueFileName(baseName: source.name, inFolderID: targetFolderID, db: db)
            let now = Int64(Date().timeIntervalSince1970)
            let newFileID = UUID().uuidString
            let copy = FileRecord(
                id: newFileID,
                name: uniqueName,
                mimeType: source.mimeType,
                size: source.size,
                chunkSize: source.chunkSize,
                sha256: source.sha256,
                folderID: targetFolderID,
                storageChatID: source.storageChatID,
                isEncrypted: source.isEncrypted,
                encryptionVersion: source.encryptionVersion,
                fileSaltHex: source.fileSaltHex,
                isExternal: source.isExternal,
                isStarred: false,
                isCurrentVersion: true,
                versionOf: nil,
                versionNumber: 1,
                deletedAt: nil,
                createdAt: now,
                updatedAt: now,
                changeSeq: try Self.allocateChangeSeq(db)
            )
            try copy.insert(db)
            for chunk in sourceChunks {
                let clonedChunk = ChunkRecord(
                    fileID: newFileID,
                    chunkID: UUID().uuidString,
                    chatID: chunk.chatID,
                    messageID: chunk.messageID,
                    tdFileID: chunk.tdFileID,
                    partIndex: chunk.partIndex,
                    plainSize: chunk.plainSize,
                    storedSize: chunk.storedSize,
                    sha256: chunk.sha256
                )
                try clonedChunk.insert(db)
            }
            try Self.upsertFTS(db, entityID: copy.id, entityType: "file", title: copy.name, body: "")
            try Self.logActivity(db, itemID: copy.id, itemName: copy.name, itemType: "FILE", actionType: "DUPLICATE", details: source.name)
            return copy
        }
    }

    public func duplicateFolder(id: String, intoParentID targetParentID: String?) throws -> FolderRecord? {
        try dbPool.write { db in
            guard let source = try FolderRecord.fetchOne(db, key: id) else { return nil }
            // Prevent pasting a folder inside itself or its own descendant
            if let targetParentID {
                var cursor: String? = targetParentID
                while let cid = cursor {
                    if cid == id { return nil }
                    cursor = try FolderRecord.fetchOne(db, key: cid)?.parentID
                }
            }
            return try Self.cloneFolderRecursive(source: source, targetParentID: targetParentID, db: db)
        }
    }

    private static func cloneFolderRecursive(source: FolderRecord, targetParentID: String?, db: Database) throws -> FolderRecord {
        let uniqueName = try makeUniqueFolderName(baseName: source.name, inParentID: targetParentID, db: db)
        let now = Int64(Date().timeIntervalSince1970)
        let copy = FolderRecord(
            id: UUID().uuidString,
            name: uniqueName,
            parentID: targetParentID,
            isStarred: false,
            deletedAt: nil,
            createdAt: now,
            updatedAt: now,
            changeSeq: try allocateChangeSeq(db)
        )
        try copy.insert(db)
        try upsertFTS(db, entityID: copy.id, entityType: "folder", title: copy.name, body: "")

        // Clone child files
        let childFiles = try FileRecord.fetchAll(
            db,
            sql: "SELECT * FROM files WHERE folder_id = ? AND is_current_version = 1 AND deleted_at IS NULL",
            arguments: [source.id]
        )
        for child in childFiles {
            let chunks = try ChunkRecord.fetchAll(
                db,
                sql: "SELECT * FROM chunks WHERE file_id = ? ORDER BY part_index ASC",
                arguments: [child.id]
            )
            let newFileID = UUID().uuidString
            let clonedFile = FileRecord(
                id: newFileID,
                name: child.name,
                mimeType: child.mimeType,
                size: child.size,
                chunkSize: child.chunkSize,
                sha256: child.sha256,
                folderID: copy.id,
                storageChatID: child.storageChatID,
                isEncrypted: child.isEncrypted,
                encryptionVersion: child.encryptionVersion,
                fileSaltHex: child.fileSaltHex,
                isExternal: child.isExternal,
                isStarred: false,
                isCurrentVersion: true,
                versionOf: nil,
                versionNumber: 1,
                deletedAt: nil,
                createdAt: now,
                updatedAt: now,
                changeSeq: try allocateChangeSeq(db)
            )
            try clonedFile.insert(db)
            for chunk in chunks {
                let clonedChunk = ChunkRecord(
                    fileID: newFileID,
                    chunkID: UUID().uuidString,
                    chatID: chunk.chatID,
                    messageID: chunk.messageID,
                    tdFileID: chunk.tdFileID,
                    partIndex: chunk.partIndex,
                    plainSize: chunk.plainSize,
                    storedSize: chunk.storedSize,
                    sha256: chunk.sha256
                )
                try clonedChunk.insert(db)
            }
            try upsertFTS(db, entityID: clonedFile.id, entityType: "file", title: clonedFile.name, body: "")
        }

        // Clone child folders
        let childFolders = try FolderRecord.fetchAll(
            db,
            sql: "SELECT * FROM folders WHERE parent_id = ? AND deleted_at IS NULL",
            arguments: [source.id]
        )
        for sub in childFolders {
            _ = try cloneFolderRecursive(source: sub, targetParentID: copy.id, db: db)
        }
        return copy
    }

    private static func makeUniqueFileName(baseName: String, inFolderID folderID: String?, db: Database) throws -> String {
        let existingNames: Set<String>
        if let folderID {
            existingNames = Set(try String.fetchAll(
                db,
                sql: "SELECT name FROM files WHERE folder_id = ? AND is_current_version = 1 AND deleted_at IS NULL",
                arguments: [folderID]
            ))
        } else {
            existingNames = Set(try String.fetchAll(
                db,
                sql: "SELECT name FROM files WHERE folder_id IS NULL AND is_current_version = 1 AND deleted_at IS NULL"
            ))
        }
        if !existingNames.contains(baseName) { return baseName }
        let ns = baseName as NSString
        let stem = ns.deletingPathExtension
        let ext = ns.pathExtension
        let copyWord = L10n.tr("filename.copyWord")
        let suffix: (Int) -> String = { idx in
            let tag = idx == 1 ? " (\(copyWord))" : " (\(copyWord) \(idx))"
            return ext.isEmpty ? "\(stem)\(tag)" : "\(stem)\(tag).\(ext)"
        }
        var n = 1
        while existingNames.contains(suffix(n)) { n += 1 }
        return suffix(n)
    }

    private static func makeUniqueFolderName(baseName: String, inParentID parentID: String?, db: Database) throws -> String {
        let existingNames: Set<String>
        if let parentID {
            existingNames = Set(try String.fetchAll(
                db,
                sql: "SELECT name FROM folders WHERE parent_id = ? AND deleted_at IS NULL",
                arguments: [parentID]
            ))
        } else {
            existingNames = Set(try String.fetchAll(
                db,
                sql: "SELECT name FROM folders WHERE parent_id IS NULL AND deleted_at IS NULL"
            ))
        }
        if !existingNames.contains(baseName) { return baseName }
        let copyWord = L10n.tr("filename.copyWord")
        var n = 1
        while true {
            let candidate = n == 1 ? "\(baseName) (\(copyWord))" : "\(baseName) (\(copyWord) \(n))"
            if !existingNames.contains(candidate) { return candidate }
            n += 1
        }
    }

    public struct FolderStats: Sendable, Equatable {
        public let fileCount: Int
        public let folderCount: Int
        public let totalBytes: Int64
    }

    public func fetchFolderStats(folderID: String) throws -> FolderStats {
        try dbPool.read { db in
            // Recursive CTE to count nested items and total bytes
            let fileRow = try Row.fetchOne(
                db,
                sql: """
                    WITH RECURSIVE sub(id) AS (
                        SELECT ?
                        UNION ALL
                        SELECT f.id FROM folders f JOIN sub s ON f.parent_id = s.id WHERE f.deleted_at IS NULL
                    )
                    SELECT COUNT(*) AS cnt, COALESCE(SUM(size), 0) AS bytes
                    FROM files
                    WHERE folder_id IN (SELECT id FROM sub)
                      AND is_current_version = 1
                      AND deleted_at IS NULL
                    """,
                arguments: [folderID]
            )
            let subFolderCount = try Int.fetchOne(
                db,
                sql: """
                    WITH RECURSIVE sub(id) AS (
                        SELECT id FROM folders WHERE parent_id = ? AND deleted_at IS NULL
                        UNION ALL
                        SELECT f.id FROM folders f JOIN sub s ON f.parent_id = s.id WHERE f.deleted_at IS NULL
                    )
                    SELECT COUNT(*) FROM sub
                    """,
                arguments: [folderID]
            ) ?? 0
            return FolderStats(
                fileCount: fileRow?["cnt"] ?? 0,
                folderCount: subFolderCount,
                totalBytes: fileRow?["bytes"] ?? 0
            )
        }
    }

    // MARK: - Incremental Changes (FileProvider SyncAnchor)

    public struct ChangeBatch: Sendable {
        public let folders: [FolderRecord]
        public let files: [FileRecord]
        public let permanentlyDeletedFolderIDs: [String]
        public let permanentlyDeletedFileIDs: [String]
        public let latestSeq: Int64
    }

    public func fetchChanges(since seq: Int64) throws -> ChangeBatch {
        try dbPool.read { db in
            let folders = try FolderRecord.fetchAll(
                db,
                sql: "SELECT * FROM folders WHERE change_seq > ? ORDER BY change_seq ASC",
                arguments: [seq]
            )
            let files = try FileRecord.fetchAll(
                db,
                sql: "SELECT * FROM files WHERE change_seq > ? AND is_current_version = 1 ORDER BY change_seq ASC",
                arguments: [seq]
            )
            let tombstones = try FoldedDeletionTombstone.fetchAll(
                db,
                sql: "SELECT * FROM deletion_tombstones WHERE change_seq > ? ORDER BY change_seq ASC",
                arguments: [seq]
            )
            let delFolders = tombstones.filter { $0.entityType == "folder" }.map(\.entityID)
            let delFiles = tombstones.filter { $0.entityType == "file" }.map(\.entityID)
            let latest = try Int64.fetchOne(
                db,
                sql: "SELECT CAST(value AS INTEGER) FROM sync_state WHERE key = 'change_seq'"
            ) ?? seq
            return ChangeBatch(
                folders: folders,
                files: files,
                permanentlyDeletedFolderIDs: delFolders,
                permanentlyDeletedFileIDs: delFiles,
                latestSeq: latest
            )
        }
    }

    // MARK: - FTS5 Search & OCR Indexing

    public func updateFileOCRText(fileID: String, text: String) throws {
        try dbPool.write { db in
            guard let file = try FileRecord.fetchOne(db, key: fileID),
                  file.deletedAt == nil,
                  file.isCurrentVersion else { return }
            try Self.upsertFTS(db, entityID: file.id, entityType: "file", title: file.name, body: text)
        }
    }

    public func search(query: String, limit: Int = 50) throws -> [SearchResultItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // Build safe FTS5 prefix query
        let terms = trimmed
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else { return [] }
        let ftsQuery = terms.map { "\"\($0)\"*" }.joined(separator: " AND ")

        return try dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT entity_id, entity_type, title,
                           snippet(search_fts, 3, '[', ']', '...', 12) AS snip
                    FROM search_fts
                    WHERE search_fts MATCH ?
                    ORDER BY bm25(search_fts, 0.0, 0.0, 5.0, 1.0)
                    LIMIT ?
                    """,
                arguments: [ftsQuery, limit]
            )
            return rows.compactMap { row -> SearchResultItem? in
                guard let id: String = row["entity_id"],
                      let typeStr: String = row["entity_type"],
                      let type = SearchResultItem.EntityType(rawValue: typeStr),
                      let title: String = row["title"] else { return nil }
                let snip: String = row["snip"] ?? ""
                return SearchResultItem(entityID: id, entityType: type, title: title, snippet: snip)
            }
        }
    }

    private static func upsertFTS(_ db: Database, entityID: String, entityType: String, title: String, body: String) throws {
        try db.execute(
            sql: "DELETE FROM search_fts WHERE entity_id = ? AND entity_type = ?",
            arguments: [entityID, entityType]
        )
        try db.execute(
            sql: "INSERT INTO search_fts (entity_id, entity_type, title, body) VALUES (?, ?, ?, ?)",
            arguments: [entityID, entityType, title, body]
        )
    }

    private static func removeFTS(_ db: Database, entityID: String, entityType: String) throws {
        try db.execute(
            sql: "DELETE FROM search_fts WHERE entity_id = ? AND entity_type = ?",
            arguments: [entityID, entityType]
        )
    }

    // MARK: - Notes

    public func saveNote(_ note: NoteRecord) throws {
        try dbPool.write { db in
            try note.save(db)
            try Self.upsertFTS(db, entityID: note.id, entityType: "note", title: note.title, body: note.content)
        }
    }

    public func listNotes() throws -> [NoteRecord] {
        try dbPool.read { db in
            try NoteRecord.fetchAll(db, sql: "SELECT * FROM notes ORDER BY is_pinned DESC, updated_at DESC")
        }
    }

    public func toggleNotePinned(id: String) throws -> Bool {
        try dbPool.write { db in
            guard var note = try NoteRecord.fetchOne(db, key: id) else { return false }
            note.isPinned.toggle()
            try note.update(db)
            return note.isPinned
        }
    }

    public func deleteNote(id: String) throws {
        try dbPool.write { db in
            try Self.removeFTS(db, entityID: id, entityType: "note")
            try db.execute(sql: "DELETE FROM notes WHERE id = ?", arguments: [id])
        }
    }

    public func attachFile(_ fileID: String, toNote noteID: String) throws {
        try dbPool.write { db in
            try NoteAttachmentRecord(noteID: noteID, fileID: fileID).save(db)
        }
    }

    public func detachFile(_ fileID: String, fromNote noteID: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "DELETE FROM note_attachments WHERE note_id = ? AND file_id = ?",
                arguments: [noteID, fileID]
            )
        }
    }

    public func fetchAttachedFiles(noteID: String) throws -> [FileRecord] {
        try dbPool.read { db in
            try FileRecord.fetchAll(
                db,
                sql: """
                    SELECT f.* FROM files f
                    INNER JOIN note_attachments na ON na.file_id = f.id
                    WHERE na.note_id = ? AND f.deleted_at IS NULL
                    ORDER BY f.name COLLATE NOCASE ASC
                    """,
                arguments: [noteID]
            )
        }
    }

    public func fetchAllNoteAttachments() throws -> [NoteAttachmentRecord] {
        try dbPool.read { db in
            try NoteAttachmentRecord.fetchAll(db)
        }
    }

    // MARK: - Mirror Rules

    public func saveMirrorRule(_ rule: MirrorRuleRecord) throws {
        try dbPool.write { db in
            try rule.save(db)
        }
    }

    public func listMirrorRules() throws -> [MirrorRuleRecord] {
        try dbPool.read { db in
            try MirrorRuleRecord.fetchAll(db, sql: "SELECT * FROM mirror_rules ORDER BY local_path ASC")
        }
    }

    public func deleteMirrorRule(id: String) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM mirror_rules WHERE id = ?", arguments: [id])
        }
    }

    public func updateMirrorSyncTimestamp(id: String, timestamp: Int64 = Int64(Date().timeIntervalSince1970)) throws {
        try dbPool.write { db in
            try db.execute(sql: "UPDATE mirror_rules SET last_sync_at = ? WHERE id = ?", arguments: [timestamp, id])
        }
    }

    // MARK: - Two-Way Mirror File State & Subtree Queries

    public func fetchMirrorFileState(ruleID: String, relPath: String) throws -> MirrorFileStateRecord? {
        try dbPool.read { db in
            try MirrorFileStateRecord.fetchOne(
                db,
                sql: "SELECT * FROM mirror_file_state WHERE rule_id = ? AND rel_path = ?",
                arguments: [ruleID, relPath]
            )
        }
    }

    public func upsertMirrorFileState(_ state: MirrorFileStateRecord) throws {
        try dbPool.write { db in
            try state.save(db)
        }
    }

    public func listMirrorFileStates(ruleID: String) throws -> [MirrorFileStateRecord] {
        try dbPool.read { db in
            try MirrorFileStateRecord.fetchAll(
                db,
                sql: "SELECT * FROM mirror_file_state WHERE rule_id = ?",
                arguments: [ruleID]
            )
        }
    }

    public struct SubtreeFileEntry: Sendable, Identifiable, Hashable {
        public let relPath: String
        public let file: FileRecord
        public let versionCount: Int

        public var id: String { file.id }

        public init(relPath: String, file: FileRecord, versionCount: Int) {
            self.relPath = relPath
            self.file = file
            self.versionCount = versionCount
        }
    }

    /// Lists all active current-version files inside `rootFolderID` (including nested subfolders)
    /// along with their relative Unix-style path (e.g. `Subfolder/doc.pdf`) and total version count.
    public func listSubtreeFiles(inFolderID rootFolderID: String) throws -> [SubtreeFileEntry] {
        try dbPool.read { db in
            // Single aggregate query eliminates N+1 version-count queries on large mirrors
            let versionCountRows = try Row.fetchAll(
                db,
                sql: "SELECT COALESCE(version_of, id) AS root_id, COUNT(*) AS cnt FROM files GROUP BY COALESCE(version_of, id)"
            )
            var versionCounts: [String: Int] = [:]
            versionCounts.reserveCapacity(versionCountRows.count)
            for row in versionCountRows {
                if let rootID: String = row["root_id"] {
                    versionCounts[rootID] = row["cnt"] ?? 1
                }
            }

            var result: [SubtreeFileEntry] = []
            var visited = Set<String>()

            func walk(folderID: String, prefix: String) throws {
                guard visited.insert(folderID).inserted else { return }

                let files = try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE folder_id = ? AND is_current_version = 1 AND deleted_at IS NULL ORDER BY name COLLATE NOCASE ASC",
                    arguments: [folderID]
                )
                for f in files {
                    let rel = prefix.isEmpty ? f.name : "\(prefix)/\(f.name)"
                    let rootID = f.versionOf ?? f.id
                    let count = versionCounts[rootID] ?? 1
                    result.append(SubtreeFileEntry(relPath: rel, file: f, versionCount: count))
                }

                let children = try FolderRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM folders WHERE parent_id = ? AND deleted_at IS NULL ORDER BY name COLLATE NOCASE ASC",
                    arguments: [folderID]
                )
                for sub in children {
                    let subPrefix = prefix.isEmpty ? sub.name : "\(prefix)/\(sub.name)"
                    try walk(folderID: sub.id, prefix: subPrefix)
                }
            }

            try walk(folderID: rootFolderID, prefix: "")
            return result
        }
    }

    /// Resolves the relative path of `file` if it lives inside `rootFolderID`'s active subtree.
    public func relativePath(of file: FileRecord, insideFolderID rootFolderID: String) throws -> String? {
        guard let folderID = file.folderID else { return nil }
        if folderID == rootFolderID {
            return file.name
        }
        let chain = try folderPath(for: folderID)
        guard let idx = chain.firstIndex(where: { $0.id == rootFolderID }) else {
            return nil
        }
        let subParts = chain[(idx + 1)...].map(\.name)
        return (subParts + [file.name]).joined(separator: "/")
    }

    // MARK: - File Cache (LRU)

    public func upsertCacheEntry(_ entry: FileCacheRecord) throws {
        try dbPool.write { db in
            try entry.save(db)
        }
    }

    public func fetchCacheEntry(fileID: String) throws -> FileCacheRecord? {
        try dbPool.read { db in
            try FileCacheRecord.fetchOne(db, key: fileID)
        }
    }

    public func touchCacheEntry(fileID: String) throws {
        try dbPool.write { db in
            let now = Int64(Date().timeIntervalSince1970)
            try db.execute(sql: "UPDATE file_cache SET last_accessed_at = ? WHERE file_id = ?", arguments: [now, fileID])
        }
    }

    public func removeCacheEntry(fileID: String) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM file_cache WHERE file_id = ?", arguments: [fileID])
        }
    }

    public func listCacheEntriesLRU() throws -> [FileCacheRecord] {
        try dbPool.read { db in
            try FileCacheRecord.fetchAll(db, sql: "SELECT * FROM file_cache ORDER BY last_accessed_at ASC")
        }
    }

    public func fetchCachedFileIDs() throws -> Set<String> {
        try dbPool.read { db in
            let entries = try FileCacheRecord.fetchAll(db)
            var valid = Set<String>()
            for e in entries where FileManager.default.fileExists(atPath: e.pathOnDisk) {
                valid.insert(e.fileID)
            }
            return valid
        }
    }

    // MARK: - Activity, Settings, Sync State, Manifest Snapshot

    public func fetchActivityLog(itemID: String? = nil, limit: Int = 50) throws -> [ActivityLogRecord] {
        try dbPool.read { db in
            if let itemID {
                return try ActivityLogRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM activity_log WHERE item_id = ? ORDER BY timestamp DESC LIMIT ?",
                    arguments: [itemID, limit]
                )
            } else {
                return try ActivityLogRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM activity_log ORDER BY timestamp DESC LIMIT ?",
                    arguments: [limit]
                )
            }
        }
    }

    private static func logActivity(_ db: Database, itemID: String, itemName: String, itemType: String, actionType: String, details: String?) throws {
        let entry = ActivityLogRecord(
            itemID: itemID,
            itemName: itemName,
            itemType: itemType,
            actionType: actionType,
            details: details
        )
        try entry.insert(db)
    }

    public func getSetting(key: String) throws -> String? {
        try dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM settings WHERE key = ?", arguments: [key])
        }
    }

    public func setSetting(key: String, value: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                arguments: [key, value]
            )
        }
    }

    public func getSyncState(key: String) throws -> String? {
        try dbPool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM sync_state WHERE key = ?", arguments: [key])
        }
    }

    public func setSyncState(key: String, value: String) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "INSERT INTO sync_state (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                arguments: [key, value]
            )
        }
    }

    public func fetchStorageStats() throws -> StorageStats {
        try dbPool.read { db in
            let totalFiles = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM files WHERE is_current_version = 1 AND deleted_at IS NULL") ?? 0
            let totalFolders = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM folders WHERE deleted_at IS NULL") ?? 0
            let totalCloudBytes = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(size), 0) FROM files WHERE deleted_at IS NULL") ?? 0
            let cachedFiles = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM file_cache") ?? 0
            let cachedBytes = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(size_bytes), 0) FROM file_cache") ?? 0
            return StorageStats(
                totalFiles: totalFiles,
                totalFolders: totalFolders,
                totalCloudBytes: totalCloudBytes,
                cachedFiles: cachedFiles,
                cachedBytes: cachedBytes
            )
        }
    }

    public func exportFullSnapshot(storageChatID: Int64? = nil) throws -> (folders: [FolderRecord], files: [FileRecord], chunks: [ChunkRecord], notes: [NoteRecord], attachments: [NoteAttachmentRecord]) {
        try dbPool.read { db in
            let folders = try FolderRecord.fetchAll(db)
            let allFiles = try FileRecord.fetchAll(db)
            let allChunks = try ChunkRecord.fetchAll(db)
            let notes = try NoteRecord.fetchAll(db)
            let allAttachments = try NoteAttachmentRecord.fetchAll(db)

            guard let targetChatID = storageChatID, targetChatID != 0 else {
                return (folders, allFiles, allChunks, notes, allAttachments)
            }

            let chunksByFile = Dictionary(grouping: allChunks, by: \.fileID)
            let files = allFiles.filter { file in
                guard file.storageChatID == targetChatID else { return false }
                let fileChunks = chunksByFile[file.id] ?? []
                return fileChunks.allSatisfy { $0.chatID == targetChatID }
            }
            let validFileIDs = Set(files.map(\.id))
            let chunks = allChunks.filter { validFileIDs.contains($0.fileID) && $0.chatID == targetChatID }
            let attachments = allAttachments.filter { validFileIDs.contains($0.fileID) }
            return (folders, files, chunks, notes, attachments)
        }
    }

    /// Removes any files/chunks belonging to a different Telegram chat (e.g. Saved Messages records
    /// that leaked into a channel's manifest or local DB) and prunes folders that ONLY contained foreign files.
    @discardableResult
    public func purgeCrossChatFiles(keepingStorageChatID targetChatID: Int64) throws -> Int {
        guard targetChatID != 0 else { return 0 }
        return try dbPool.write { db in
            let allFiles = try FileRecord.fetchAll(db)
            let allChunks = try ChunkRecord.fetchAll(db)
            let chunksByFile = Dictionary(grouping: allChunks, by: \.fileID)

            var foreignFileIDs: [String] = []
            var foldersWithForeign = Set<String>()
            var foldersWithValid = Set<String>()

            for file in allFiles {
                let fChunks = chunksByFile[file.id] ?? []
                let belongs = (file.storageChatID == targetChatID) && fChunks.allSatisfy { $0.chatID == targetChatID }
                if belongs {
                    if let fid = file.folderID { foldersWithValid.insert(fid) }
                } else {
                    foreignFileIDs.append(file.id)
                    if let fid = file.folderID { foldersWithForeign.insert(fid) }
                }
            }

            guard !foreignFileIDs.isEmpty else { return 0 }

            for fileID in foreignFileIDs {
                try db.execute(sql: "DELETE FROM file_cache WHERE file_id = ?", arguments: [fileID])
                try db.execute(sql: "DELETE FROM chunks WHERE file_id = ?", arguments: [fileID])
                try db.execute(sql: "DELETE FROM files WHERE id = ?", arguments: [fileID])
                try Self.removeFTS(db, entityID: fileID, entityType: "file")
            }

            // Prune folders that exclusively held foreign files and have no remaining valid children
            let candidateFolders = foldersWithForeign.subtracting(foldersWithValid)
            for folderID in candidateFolders {
                let remainingFiles = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM files WHERE folder_id = ?",
                    arguments: [folderID]
                ) ?? 0
                let remainingSubfolders = try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM folders WHERE parent_id = ?",
                    arguments: [folderID]
                ) ?? 0
                if remainingFiles == 0 && remainingSubfolders == 0 {
                    try db.execute(sql: "DELETE FROM folders WHERE id = ?", arguments: [folderID])
                    try Self.removeFTS(db, entityID: folderID, entityType: "folder")
                }
            }

            _ = try Self.allocateChangeSeq(db)
            return foreignFileIDs.count
        }
    }

    /// Returns permanent-deletion tombstones for `storageChatID` (plus folder tombstones where `storageChatID == 0`),
    /// pruning ancient tombstones older than `maxAgeSeconds` (default 90 days) so manifests stay compact.
    public func listTombstones(
        storageChatID: Int64? = nil,
        maxAgeSeconds: Int64 = 90 * 24 * 3600
    ) throws -> [FoldedDeletionTombstone] {
        let cutoff = Int64(Date().timeIntervalSince1970) - maxAgeSeconds
        return try dbPool.write { db in
            try db.execute(sql: "DELETE FROM deletion_tombstones WHERE deleted_at < ?", arguments: [cutoff])
            if let chatID = storageChatID, chatID != 0 {
                return try FoldedDeletionTombstone.fetchAll(
                    db,
                    sql: "SELECT * FROM deletion_tombstones WHERE storage_chat_id = ? OR storage_chat_id = 0 ORDER BY deleted_at ASC",
                    arguments: [chatID]
                )
            } else {
                return try FoldedDeletionTombstone.fetchAll(
                    db,
                    sql: "SELECT * FROM deletion_tombstones ORDER BY deleted_at ASC"
                )
            }
        }
    }

    /// Imports a remote manifest snapshot using strict differential upserts and permanent-deletion tombstones.
    /// Unchanged folders, files, chunks, and notes are skipped completely with ZERO SQLite writes
    /// and ZERO `change_seq` bumps (preventing 16,000+ item FileProvider reconciliation storms).
    /// Returns the total number of folders, files, chunks, notes, attachments, or tombstones actually applied.
    @discardableResult
    public func importManifestSnapshot(
        folders: [FolderRecord],
        files: [FileRecord],
        chunks: [ChunkRecord],
        notes: [NoteRecord],
        attachments: [NoteAttachmentRecord],
        tombstones: [FoldedDeletionTombstone] = [],
        expectedStorageChatID: Int64? = nil
    ) throws -> Int {
        try dbPool.write { db in
            // Pre-load existing state in single sequential reads (O(N) in RAM instead of 50,000+ per-row SELECTs)
            var existingFolders = Dictionary(uniqueKeysWithValues: try FolderRecord.fetchAll(db).map { ($0.id, $0) })
            var existingFiles = Dictionary(uniqueKeysWithValues: try FileRecord.fetchAll(db).map { ($0.id, $0) })
            let allExistingChunkList = try ChunkRecord.fetchAll(db)
            let existingChunks = Dictionary(
                uniqueKeysWithValues: allExistingChunkList.map { ("\($0.fileID):\($0.partIndex)", $0) }
            )
            let existingChunksByFile = Dictionary(grouping: allExistingChunkList, by: \.fileID)
            var existingNotes = Dictionary(uniqueKeysWithValues: try NoteRecord.fetchAll(db).map { ($0.id, $0) })
            let existingAttachments = Set(try NoteAttachmentRecord.fetchAll(db).map { "\($0.noteID):\($0.fileID)" })
            var existingTombstones = Dictionary(
                uniqueKeysWithValues: try FoldedDeletionTombstone.fetchAll(db).map { ("\($0.entityType):\($0.entityID)", $0) }
            )

            var allocatedSeq: Int64? = nil
            func ensureChangeSeq() throws -> Int64 {
                if let seq = allocatedSeq { return seq }
                let next = try Self.allocateChangeSeq(db)
                allocatedSeq = next
                return next
            }

            var changedCount = 0

            // 0. Merge & apply permanent-deletion tombstones FIRST so permanently deleted items on Mac #1
            //    are purged on Mac #2 and never resurrect back into the manifest!
            for var ts in tombstones {
                if let targetChatID = expectedStorageChatID, targetChatID != 0,
                   ts.storageChatID != 0, ts.storageChatID != targetChatID {
                    continue
                }
                let tsKey = "\(ts.entityType):\(ts.entityID)"
                var needsSave = false
                if let prev = existingTombstones[tsKey] {
                    if ts.deletedAt > prev.deletedAt {
                        ts.changeSeq = prev.changeSeq
                        needsSave = true
                    }
                } else {
                    ts.changeSeq = 0
                    needsSave = true
                }

                if ts.entityType == "file" {
                    // Purge matching file and any sibling versions whose updatedAt <= ts.deletedAt
                    let victims = existingFiles.values.filter {
                        ($0.id == ts.entityID || $0.versionOf == ts.entityID) && $0.updatedAt <= ts.deletedAt
                    }
                    if !victims.isEmpty {
                        let seq = try ensureChangeSeq()
                        ts.changeSeq = seq
                        needsSave = true
                        for v in victims {
                            try db.execute(sql: "DELETE FROM file_cache WHERE file_id = ?", arguments: [v.id])
                            try db.execute(sql: "DELETE FROM chunks WHERE file_id = ?", arguments: [v.id])
                            try db.execute(sql: "DELETE FROM files WHERE id = ?", arguments: [v.id])
                            try Self.removeFTS(db, entityID: v.id, entityType: "file")
                            existingFiles.removeValue(forKey: v.id)
                            changedCount += 1
                        }
                    }
                } else if ts.entityType == "folder" {
                    if let victim = existingFolders[ts.entityID], victim.updatedAt <= ts.deletedAt {
                        let seq = try ensureChangeSeq()
                        ts.changeSeq = seq
                        needsSave = true
                        try db.execute(sql: "DELETE FROM folders WHERE id = ?", arguments: [victim.id])
                        try Self.removeFTS(db, entityID: victim.id, entityType: "folder")
                        existingFolders.removeValue(forKey: victim.id)
                        changedCount += 1
                    }
                }

                if needsSave {
                    try ts.save(db)
                    existingTombstones[tsKey] = ts
                }
            }

            // Pre-filter files to reject junk and (when expectedStorageChatID is set) any cross-chat leaks
            let chunksByFile = Dictionary(grouping: chunks, by: \.fileID)
            var keptFiles: [FileRecord] = []
            keptFiles.reserveCapacity(files.count)
            var foldersWithKeptFiles = Set<String>()
            var foldersWithForeignFiles = Set<String>()

            for f in files {
                let isJunk = f.isExternal && (
                    f.name.hasPrefix("FOLDED_")
                    || f.name.hasPrefix("FOLDED-")
                    || f.name.hasPrefix("commit-")
                    || f.name.hasPrefix("folded_manifest")
                )
                if isJunk { continue }

                if let targetChatID = expectedStorageChatID, targetChatID != 0 {
                    let fChunks = chunksByFile[f.id] ?? []
                    let matchesChat = (f.storageChatID == targetChatID) && fChunks.allSatisfy { $0.chatID == targetChatID }
                    if !matchesChat {
                        if let fid = f.folderID { foldersWithForeignFiles.insert(fid) }
                        continue
                    }
                }
                keptFiles.append(f)
                if let fid = f.folderID { foldersWithKeptFiles.insert(fid) }
            }

            // Skip folders that ONLY existed to hold leaked cross-chat files
            let foreignOnlyFolderIDs = foldersWithForeignFiles.subtracting(foldersWithKeptFiles)
            let filteredFolders = folders.filter { !foreignOnlyFolderIDs.contains($0.id) }

            // Topologically sort folders (parents before children) to satisfy parent_id foreign keys
            let folderByID = Dictionary(uniqueKeysWithValues: filteredFolders.map { ($0.id, $0) })
            var sortedFolders: [FolderRecord] = []
            sortedFolders.reserveCapacity(filteredFolders.count)
            var placed = Set<String>()

            func place(_ folder: FolderRecord, stack: inout Set<String>) {
                guard !placed.contains(folder.id), !stack.contains(folder.id) else { return }
                stack.insert(folder.id)
                if let pid = folder.parentID, let parent = folderByID[pid] {
                    place(parent, stack: &stack)
                }
                stack.remove(folder.id)
                placed.insert(folder.id)
                sortedFolders.append(folder)
            }
            for f in filteredFolders {
                var stack = Set<String>()
                place(f, stack: &stack)
            }

            let validFolderIDs = Set(sortedFolders.map(\.id))
            for var folder in sortedFolders {
                if let ts = existingTombstones["folder:\(folder.id)"], ts.deletedAt >= folder.updatedAt {
                    continue
                }
                if let pid = folder.parentID, !validFolderIDs.contains(pid), existingFolders[pid] == nil {
                    folder.parentID = nil
                }
                if let existing = existingFolders[folder.id] {
                    if existing.updatedAt > folder.updatedAt {
                        continue
                    }
                    if existing.updatedAt == folder.updatedAt
                        && existing.name == folder.name
                        && existing.parentID == folder.parentID
                        && existing.deletedAt == folder.deletedAt
                        && existing.isStarred == folder.isStarred {
                        continue
                    }
                }
                folder.changeSeq = try ensureChangeSeq()
                try folder.save(db)
                existingFolders[folder.id] = folder
                changedCount += 1
                if folder.deletedAt == nil {
                    try Self.upsertFTS(db, entityID: folder.id, entityType: "folder", title: folder.name, body: "")
                } else {
                    try Self.removeFTS(db, entityID: folder.id, entityType: "folder")
                }
            }

            let keptFileIDs = Set(keptFiles.map(\.id))
            var rejectedOlderFileIDs = Set<String>()
            for var file in keptFiles {
                if let ts = existingTombstones["file:\(file.id)"], ts.deletedAt >= file.updatedAt {
                    rejectedOlderFileIDs.insert(file.id)
                    continue
                }
                if let rootTS = existingTombstones["file:\(file.canonicalRootID)"], rootTS.deletedAt >= file.updatedAt {
                    rejectedOlderFileIDs.insert(file.id)
                    continue
                }
                if let fid = file.folderID, existingFolders[fid] == nil {
                    file.folderID = nil
                }
                if let existing = existingFiles[file.id] {
                    if existing.updatedAt > file.updatedAt {
                        // Reject stale remote FileRecord AND block its stale chunks from tearing metadata!
                        rejectedOlderFileIDs.insert(file.id)
                        continue
                    }
                    if existing.updatedAt == file.updatedAt
                        && existing.name == file.name
                        && existing.folderID == file.folderID
                        && existing.deletedAt == file.deletedAt
                        && existing.isCurrentVersion == file.isCurrentVersion
                        && existing.size == file.size
                        && existing.chunkSize == file.chunkSize
                        && existing.sha256 == file.sha256
                        && existing.isStarred == file.isStarred
                        && existing.versionNumber == file.versionNumber
                        && existing.isEncrypted == file.isEncrypted
                        && existing.encryptionVersion == file.encryptionVersion
                        && existing.fileSaltHex == file.fileSaltHex
                        && existing.isExternal == file.isExternal {
                        continue
                    }
                    // If underlying plaintext content changed for the same file ID, invalidate stale local cache row
                    if existing.sha256 != file.sha256 || existing.size != file.size {
                        try db.execute(sql: "DELETE FROM file_cache WHERE file_id = ?", arguments: [file.id])
                    }
                }
                file.changeSeq = try ensureChangeSeq()
                try file.save(db)
                existingFiles[file.id] = file
                changedCount += 1
                if file.isCurrentVersion && file.deletedAt == nil {
                    try Self.upsertFTS(db, entityID: file.id, entityType: "file", title: file.name, body: "")
                } else {
                    try Self.removeFTS(db, entityID: file.id, entityType: "file")
                }
            }

            var incomingPartsByFile: [String: Set<Int>] = [:]
            for chunk in chunks where keptFileIDs.contains(chunk.fileID) && !rejectedOlderFileIDs.contains(chunk.fileID) {
                if let targetChatID = expectedStorageChatID, targetChatID != 0, chunk.chatID != targetChatID {
                    continue
                }
                guard existingFiles[chunk.fileID] != nil else { continue }
                incomingPartsByFile[chunk.fileID, default: []].insert(chunk.partIndex)
                let cKey = "\(chunk.fileID):\(chunk.partIndex)"
                if let existing = existingChunks[cKey],
                   existing.chunkID == chunk.chunkID,
                   existing.chatID == chunk.chatID,
                   existing.messageID == chunk.messageID,
                   existing.tdFileID == chunk.tdFileID,
                   existing.plainSize == chunk.plainSize,
                   existing.storedSize == chunk.storedSize,
                   existing.sha256 == chunk.sha256 {
                    continue
                }
                try chunk.save(db)
                changedCount += 1
            }

            // Prune orphan tail chunks when a file was re-chunked/consolidated into fewer parts (e.g. 3 x 500 MB -> 1 x 1.9 GB)
            for fileID in keptFileIDs where !rejectedOlderFileIDs.contains(fileID) {
                guard let oldFileChunks = existingChunksByFile[fileID], !oldFileChunks.isEmpty else { continue }
                guard let incomingParts = incomingPartsByFile[fileID], !incomingParts.isEmpty else { continue }
                for oldChunk in oldFileChunks where !incomingParts.contains(oldChunk.partIndex) {
                    try db.execute(
                        sql: "DELETE FROM chunks WHERE file_id = ? AND part_index = ?",
                        arguments: [fileID, oldChunk.partIndex]
                    )
                    _ = try ensureChangeSeq()
                    changedCount += 1
                }
            }
            for note in notes {
                if let existing = existingNotes[note.id] {
                    if existing.updatedAt > note.updatedAt {
                        continue
                    }
                    if existing.updatedAt == note.updatedAt
                        && existing.title == note.title
                        && existing.content == note.content
                        && existing.isPinned == note.isPinned {
                        continue
                    }
                }
                try note.save(db)
                existingNotes[note.id] = note
                changedCount += 1
                try Self.upsertFTS(db, entityID: note.id, entityType: "note", title: note.title, body: note.content)
            }
            for att in attachments where keptFileIDs.contains(att.fileID) {
                let aKey = "\(att.noteID):\(att.fileID)"
                guard !existingAttachments.contains(aKey),
                      existingNotes[att.noteID] != nil,
                      existingFiles[att.fileID] != nil else { continue }
                try att.save(db)
                changedCount += 1
            }

            return changedCount
        }
    }

    public func purgeAllUserData() throws {
        try dbPool.write { db in
            try db.execute(sql: """
                DELETE FROM note_attachments;
                DELETE FROM notes;
                DELETE FROM chunks;
                DELETE FROM file_cache;
                DELETE FROM mirror_file_state;
                DELETE FROM mirror_rules;
                DELETE FROM deletion_tombstones;
                DELETE FROM files;
                DELETE FROM folders;
                DELETE FROM activity_log;
                DELETE FROM sync_state;
                DELETE FROM search_fts;
                DELETE FROM ipc_jobs;
                DELETE FROM maintenance_pending_deletes;
                DELETE FROM maintenance_job_items;
                DELETE FROM maintenance_jobs;
                """)
        }
    }

    // MARK: - App Group SQLite IPC Queue (100% App Sandbox Compatible)

    public struct IPCJobRow: Codable, FetchableRecord, PersistableRecord, Sendable {
        public static let databaseTableName = "ipc_jobs"
        public var id: String
        public var requestJSON: String
        public var status: String // pending, running, done, failed
        public var progressDone: Int64
        public var progressTotal: Int64
        public var responseJSON: String?
        public var errorMessage: String?
        public var createdAt: Int64
        public var updatedAt: Int64

        public enum CodingKeys: String, CodingKey {
            case id, status
            case requestJSON = "request_json"
            case progressDone = "progress_done"
            case progressTotal = "progress_total"
            case responseJSON = "response_json"
            case errorMessage = "error_message"
            case createdAt = "created_at"
            case updatedAt = "updated_at"
        }
    }

    public func enqueueIPCJob(id: String, requestJSON: String) throws {
        try dbPool.write { db in
            let now = Int64(Date().timeIntervalSince1970)
            let row = IPCJobRow(
                id: id,
                requestJSON: requestJSON,
                status: "pending",
                progressDone: 0,
                progressTotal: 0,
                responseJSON: nil,
                errorMessage: nil,
                createdAt: now,
                updatedAt: now
            )
            try row.insert(db)
        }
    }

    public func claimPendingIPCJobs() throws -> [IPCJobRow] {
        try dbPool.write { db in
            let pending = try IPCJobRow.fetchAll(
                db,
                sql: "SELECT * FROM ipc_jobs WHERE status = 'pending' ORDER BY created_at ASC"
            )
            let now = Int64(Date().timeIntervalSince1970)
            for job in pending {
                try db.execute(
                    sql: "UPDATE ipc_jobs SET status = 'running', updated_at = ? WHERE id = ?",
                    arguments: [now, job.id]
                )
            }
            return pending
        }
    }

    public func updateIPCJobProgress(id: String, done: Int64, total: Int64) throws {
        try dbPool.write { db in
            let now = Int64(Date().timeIntervalSince1970)
            try db.execute(
                sql: "UPDATE ipc_jobs SET progress_done = ?, progress_total = ?, updated_at = ? WHERE id = ?",
                arguments: [done, total, now, id]
            )
        }
    }

    public func completeIPCJob(id: String, responseJSON: String) throws {
        try dbPool.write { db in
            let now = Int64(Date().timeIntervalSince1970)
            try db.execute(
                sql: "UPDATE ipc_jobs SET status = 'done', response_json = ?, updated_at = ? WHERE id = ?",
                arguments: [responseJSON, now, id]
            )
        }
    }

    public func failIPCJob(id: String, errorMessage: String) throws {
        try dbPool.write { db in
            let now = Int64(Date().timeIntervalSince1970)
            try db.execute(
                sql: "UPDATE ipc_jobs SET status = 'failed', error_message = ?, updated_at = ? WHERE id = ?",
                arguments: [errorMessage, now, id]
            )
        }
    }

    public func fetchIPCJob(id: String) throws -> IPCJobRow? {
        try dbPool.read { db in
            try IPCJobRow.fetchOne(db, key: id)
        }
    }

    public func deleteIPCJob(id: String) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM ipc_jobs WHERE id = ?", arguments: [id])
        }
    }

    public func cleanupStaleIPCJobs(olderThanSeconds: Int64 = 300) throws {
        try dbPool.write { db in
            let cutoff = Int64(Date().timeIntervalSince1970) - olderThanSeconds
            try db.execute(sql: "DELETE FROM ipc_jobs WHERE updated_at < ?", arguments: [cutoff])
        }
    }

    // MARK: - Storage Format Audit, Atomic In-Place Rewrite & Resumable Maintenance Checkpoints

    public func fetchStorageAuditInputs(storageChatID: Int64) throws -> (files: [FileRecord], chunkCounts: [String: Int]) {
        try dbPool.read { db in
            let files: [FileRecord]
            if storageChatID != 0 {
                files = try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE storage_chat_id = ? AND deleted_at IS NULL",
                    arguments: [storageChatID]
                )
            } else {
                files = try FileRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM files WHERE deleted_at IS NULL"
                )
            }

            let rows = try Row.fetchAll(
                db,
                sql: "SELECT file_id, COUNT(*) AS cnt FROM chunks GROUP BY file_id"
            )
            var counts: [String: Int] = [:]
            counts.reserveCapacity(rows.count)
            for row in rows {
                if let fid: String = row["file_id"], let cnt: Int = row["cnt"] {
                    counts[fid] = cnt
                }
            }
            return (files, counts)
        }
    }

    public func fetchAllActiveFolders() throws -> [FolderRecord] {
        try dbPool.read { db in
            try FolderRecord.fetchAll(
                db,
                sql: "SELECT * FROM folders WHERE deleted_at IS NULL ORDER BY name ASC"
            )
        }
    }

    public func countChunkReferences(chatID: Int64, messageID: Int64) throws -> Int {
        try dbPool.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM chunks WHERE chat_id = ? AND message_id = ?",
                arguments: [chatID, messageID]
            ) ?? 0
        }
    }

    public enum MaintenanceCommitConflictError: Error, Sendable, Equatable {
        case fileMissingOrTrashed
        case concurrentChunkMutation
    }

    /// Lightweight O(1)-allocation crawler helper returning known chunk Telegram message IDs
    /// and permanently deleted file tombstones for `storageChatID` (prevents 60s full-snapshot allocations
    /// and prevents deleted external files from ever resurrecting).
    public func fetchCrawlerExclusionSets(storageChatID: Int64) throws -> (knownMessageIDs: Set<Int64>, tombstonedFileIDs: Set<String>) {
        try dbPool.read { db in
            let msgIDs = try Int64.fetchAll(
                db,
                sql: "SELECT DISTINCT message_id FROM chunks WHERE chat_id = ?",
                arguments: [storageChatID]
            )
            let tombIDs = try String.fetchAll(
                db,
                sql: "SELECT entity_id FROM deletion_tombstones WHERE entity_type = 'file' AND (storage_chat_id = ? OR storage_chat_id = 0)",
                arguments: [storageChatID]
            )
            return (Set(msgIDs), Set(tombIDs))
        }
    }

    /// Atomically replaces all chunks & format/encryption metadata for `fileID` in-place,
    /// strictly preserving live `name`, `folderID`, `isStarred`, `createdAt`, `versionNumber`,
    /// `versionOf`, and `isCurrentVersion` (so concurrent Finder or multi-Mac renames, moves, or `v2` uploads
    /// are NEVER clobbered!). When `expectedOldMessageIDs` is supplied, verifies optimistic concurrency:
    /// aborts with `MaintenanceCommitConflictError` if the file was trashed/deleted or its chunks were already
    /// replaced concurrently while maintenance was downloading/uploading.
    @discardableResult
    public func replaceFileChunksInPlace(
        fileID: String,
        newChunks: [ChunkRecord],
        newChunkSize: Int64,
        newSHA256: String,
        isEncrypted: Bool,
        encryptionVersion: Int,
        fileSaltHex: String?,
        clearExternalFlag: Bool,
        expectedOldMessageIDs: Set<Int64>? = nil
    ) throws -> [ChunkRecord] {
        try dbPool.write { db in
            guard var file = try FileRecord.fetchOne(db, key: fileID) else {
                if expectedOldMessageIDs != nil {
                    throw MaintenanceCommitConflictError.fileMissingOrTrashed
                }
                return []
            }
            if expectedOldMessageIDs != nil && file.deletedAt != nil {
                throw MaintenanceCommitConflictError.fileMissingOrTrashed
            }
            let oldChunks = try ChunkRecord.fetchAll(
                db,
                sql: "SELECT * FROM chunks WHERE file_id = ? ORDER BY part_index ASC",
                arguments: [fileID]
            )
            if let expectedOldMessageIDs {
                let liveIDs = Set(oldChunks.map(\.messageID))
                if liveIDs != expectedOldMessageIDs {
                    throw MaintenanceCommitConflictError.concurrentChunkMutation
                }
            }

            try db.execute(sql: "DELETE FROM chunks WHERE file_id = ?", arguments: [fileID])
            for var chunk in newChunks {
                chunk.fileID = fileID
                try chunk.insert(db)
            }

            file.chunkSize = max(1, newChunkSize)
            file.sha256 = newSHA256
            file.isEncrypted = isEncrypted
            file.encryptionVersion = isEncrypted ? max(1, encryptionVersion) : 0
            file.fileSaltHex = isEncrypted ? fileSaltHex : nil
            if clearExternalFlag {
                file.isExternal = false
            }
            let now = Int64(Date().timeIntervalSince1970)
            file.updatedAt = max(file.updatedAt + 1, now)
            file.changeSeq = try Self.allocateChangeSeq(db)
            try file.update(db)

            return oldChunks
        }
    }

    public func createMaintenanceJob(_ job: MaintenanceJobRecord, items: [MaintenanceJobItemRecord]) throws {
        let optionsData = try JSONEncoder().encode(job.options)
        let optionsJSON = String(data: optionsData, encoding: .utf8) ?? "{}"
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM maintenance_pending_deletes WHERE job_id = ?", arguments: [job.id])
            try db.execute(sql: "DELETE FROM maintenance_job_items WHERE job_id = ?", arguments: [job.id])
            try db.execute(sql: "DELETE FROM maintenance_jobs WHERE id = ?", arguments: [job.id])

            try db.execute(
                sql: """
                INSERT INTO maintenance_jobs (
                    id, operation, status, options_json, storage_chat_id,
                    total_files, total_bytes, completed_files, completed_bytes,
                    skipped_files, failed_files, was_interrupted, last_error,
                    created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    job.id, job.operation.rawValue, job.status.rawValue, optionsJSON, job.storageChatID,
                    job.totalFiles, job.totalBytes, job.completedFiles, job.completedBytes,
                    job.skippedFiles, job.failedFiles, job.wasInterrupted ? 1 : 0, job.lastError,
                    job.createdAt, job.updatedAt
                ]
            )

            for item in items {
                try db.execute(
                    sql: """
                    INSERT INTO maintenance_job_items (
                        job_id, file_id, file_name, file_size, status, error_message, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        job.id, item.fileID, item.fileName, item.fileSize,
                        item.status.rawValue, item.errorMessage, item.updatedAt
                    ]
                )
            }
        }
    }

    private static func decodeMaintenanceJob(from row: Row) -> MaintenanceJobRecord? {
        guard let id: String = row["id"],
              let opRaw: String = row["operation"],
              let op = MaintenanceOperation(rawValue: opRaw),
              let statusRaw: String = row["status"],
              let status = MaintenanceJobStatus(rawValue: statusRaw),
              let optionsJSON: String = row["options_json"],
              let optionsData = optionsJSON.data(using: .utf8),
              let options = try? JSONDecoder().decode(MaintenanceOptions.self, from: optionsData)
        else { return nil }

        return MaintenanceJobRecord(
            id: id,
            operation: op,
            status: status,
            options: options,
            storageChatID: row["storage_chat_id"] ?? 0,
            totalFiles: row["total_files"] ?? 0,
            totalBytes: row["total_bytes"] ?? 0,
            completedFiles: row["completed_files"] ?? 0,
            completedBytes: row["completed_bytes"] ?? 0,
            skippedFiles: row["skipped_files"] ?? 0,
            failedFiles: row["failed_files"] ?? 0,
            wasInterrupted: (row["was_interrupted"] as Int? ?? 0) != 0,
            lastError: row["last_error"],
            createdAt: row["created_at"] ?? 0,
            updatedAt: row["updated_at"] ?? 0
        )
    }

    public func fetchActiveMaintenanceJob(jobID: String = MaintenanceJobRecord.activeJobID) throws -> MaintenanceJobRecord? {
        try dbPool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM maintenance_jobs WHERE id = ?",
                arguments: [jobID]
            ) else { return nil }
            return Self.decodeMaintenanceJob(from: row)
        }
    }

    /// Crash / power-loss / quit recovery: resets any items left `inProgress` back to `pending`
    /// and transitions an active `running` / `waitingNetwork` job to `.paused` with `wasInterrupted = true`
    /// so the user can resume cleanly on the next launch without losing a single file.
    @discardableResult
    public func recoverInterruptedMaintenanceJob(jobID: String = MaintenanceJobRecord.activeJobID) throws -> MaintenanceJobRecord? {
        try dbPool.write { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM maintenance_jobs WHERE id = ?",
                arguments: [jobID]
            ), var job = Self.decodeMaintenanceJob(from: row) else {
                return nil
            }

            let now = Int64(Date().timeIntervalSince1970)
            try db.execute(
                sql: "UPDATE maintenance_job_items SET status = 'pending', updated_at = ? WHERE job_id = ? AND status = 'inProgress'",
                arguments: [now, jobID]
            )

            // Recompute exact counters from items table to guarantee mathematical consistency after crashes
            let doneCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'done'", arguments: [jobID]) ?? 0
            let doneBytes = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(file_size), 0) FROM maintenance_job_items WHERE job_id = ? AND status = 'done'", arguments: [jobID]) ?? 0
            let skippedCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'skipped'", arguments: [jobID]) ?? 0
            let failedCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'failed'", arguments: [jobID]) ?? 0
            let pendingCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'pending'", arguments: [jobID]) ?? 0

            job.completedFiles = doneCount
            job.completedBytes = doneBytes
            job.skippedFiles = skippedCount
            job.failedFiles = failedCount
            job.updatedAt = now

            if pendingCount == 0 && (job.status == .running || job.status == .waitingNetwork || job.status == .paused) {
                job.status = .completed
                job.wasInterrupted = false
            } else if job.status == .running || job.status == .waitingNetwork {
                job.status = .paused
                job.wasInterrupted = true
            }

            try db.execute(
                sql: """
                UPDATE maintenance_jobs
                SET status = ?, completed_files = ?, completed_bytes = ?, skipped_files = ?, failed_files = ?,
                    was_interrupted = ?, updated_at = ?
                WHERE id = ?
                """,
                arguments: [
                    job.status.rawValue, job.completedFiles, job.completedBytes,
                    job.skippedFiles, job.failedFiles, job.wasInterrupted ? 1 : 0, now, jobID
                ]
            )
            return job
        }
    }

    public func resetInProgressMaintenanceItems(jobID: String = MaintenanceJobRecord.activeJobID) throws {
        try dbPool.write { db in
            let now = Int64(Date().timeIntervalSince1970)
            try db.execute(
                sql: "UPDATE maintenance_job_items SET status = 'pending', updated_at = ? WHERE job_id = ? AND status = 'inProgress'",
                arguments: [now, jobID]
            )
        }
    }

    public func claimNextPendingMaintenanceItem(jobID: String = MaintenanceJobRecord.activeJobID) throws -> MaintenanceJobItemRecord? {
        try dbPool.write { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM maintenance_job_items WHERE job_id = ? AND status = 'pending' ORDER BY rowid ASC LIMIT 1",
                arguments: [jobID]
            ), let fileID: String = row["file_id"], let fileName: String = row["file_name"] else {
                return nil
            }
            let fileSize: Int64 = row["file_size"] ?? 0
            let now = Int64(Date().timeIntervalSince1970)
            try db.execute(
                sql: "UPDATE maintenance_job_items SET status = 'inProgress', updated_at = ? WHERE job_id = ? AND file_id = ?",
                arguments: [now, jobID, fileID]
            )
            return MaintenanceJobItemRecord(
                jobID: jobID,
                fileID: fileID,
                fileName: fileName,
                fileSize: fileSize,
                status: .inProgress,
                errorMessage: nil,
                updatedAt: now
            )
        }
    }

    @discardableResult
    public func completeMaintenanceItem(
        jobID: String = MaintenanceJobRecord.activeJobID,
        fileID: String,
        status: MaintenanceItemStatus,
        errorMessage: String? = nil
    ) throws -> MaintenanceJobRecord? {
        try dbPool.write { db in
            let now = Int64(Date().timeIntervalSince1970)
            try db.execute(
                sql: "UPDATE maintenance_job_items SET status = ?, error_message = ?, updated_at = ? WHERE job_id = ? AND file_id = ?",
                arguments: [status.rawValue, errorMessage, now, jobID, fileID]
            )

            let doneCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'done'", arguments: [jobID]) ?? 0
            let doneBytes = try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(file_size), 0) FROM maintenance_job_items WHERE job_id = ? AND status = 'done'", arguments: [jobID]) ?? 0
            let skippedCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'skipped'", arguments: [jobID]) ?? 0
            let failedCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'failed'", arguments: [jobID]) ?? 0

            try db.execute(
                sql: """
                UPDATE maintenance_jobs
                SET completed_files = ?, completed_bytes = ?, skipped_files = ?, failed_files = ?, updated_at = ?
                WHERE id = ?
                """,
                arguments: [doneCount, doneBytes, skippedCount, failedCount, now, jobID]
            )

            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM maintenance_jobs WHERE id = ?", arguments: [jobID]) else {
                return nil
            }
            return Self.decodeMaintenanceJob(from: row)
        }
    }

    public func updateMaintenanceJobStatus(
        jobID: String = MaintenanceJobRecord.activeJobID,
        status: MaintenanceJobStatus,
        lastError: String? = nil,
        wasInterrupted: Bool? = nil
    ) throws {
        try dbPool.write { db in
            let now = Int64(Date().timeIntervalSince1970)
            if let wasInterrupted {
                try db.execute(
                    sql: "UPDATE maintenance_jobs SET status = ?, last_error = ?, was_interrupted = ?, updated_at = ? WHERE id = ?",
                    arguments: [status.rawValue, lastError, wasInterrupted ? 1 : 0, now, jobID]
                )
            } else {
                try db.execute(
                    sql: "UPDATE maintenance_jobs SET status = ?, last_error = ?, updated_at = ? WHERE id = ?",
                    arguments: [status.rawValue, lastError, now, jobID]
                )
            }
        }
    }

    public func enqueueMaintenancePendingDeletes(
        jobID: String = MaintenanceJobRecord.activeJobID,
        entries: [MaintenancePendingDelete]
    ) throws {
        guard !entries.isEmpty else { return }
        try dbPool.write { db in
            for entry in entries where entry.messageID != 0 {
                try db.execute(
                    sql: """
                    INSERT OR IGNORE INTO maintenance_pending_deletes (job_id, chat_id, message_id, is_external)
                    VALUES (?, ?, ?, ?)
                    """,
                    arguments: [jobID, entry.chatID, entry.messageID, entry.isExternal ? 1 : 0]
                )
            }
        }
    }

    public func listMaintenancePendingDeletes(jobID: String = MaintenanceJobRecord.activeJobID) throws -> [MaintenancePendingDelete] {
        try dbPool.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: "SELECT chat_id, message_id, is_external FROM maintenance_pending_deletes WHERE job_id = ?",
                arguments: [jobID]
            )
            return rows.compactMap { row in
                guard let chatID: Int64 = row["chat_id"], let msgID: Int64 = row["message_id"] else { return nil }
                let isExt: Bool = (row["is_external"] as Int? ?? 0) != 0
                return MaintenancePendingDelete(chatID: chatID, messageID: msgID, isExternal: isExt)
            }
        }
    }

    public func clearMaintenancePendingDeletes(
        jobID: String = MaintenanceJobRecord.activeJobID,
        entries: [MaintenancePendingDelete]
    ) throws {
        guard !entries.isEmpty else { return }
        try dbPool.write { db in
            for entry in entries {
                try db.execute(
                    sql: "DELETE FROM maintenance_pending_deletes WHERE job_id = ? AND chat_id = ? AND message_id = ?",
                    arguments: [jobID, entry.chatID, entry.messageID]
                )
            }
        }
    }

    public func deleteMaintenanceJob(jobID: String = MaintenanceJobRecord.activeJobID) throws {
        try dbPool.write { db in
            try db.execute(sql: "DELETE FROM maintenance_pending_deletes WHERE job_id = ?", arguments: [jobID])
            try db.execute(sql: "DELETE FROM maintenance_job_items WHERE job_id = ?", arguments: [jobID])
            try db.execute(sql: "DELETE FROM maintenance_jobs WHERE id = ?", arguments: [jobID])
        }
    }

    public func listMaintenanceItemCounts(jobID: String = MaintenanceJobRecord.activeJobID) throws -> (done: Int, skipped: Int, failed: Int, inProgress: Int, pending: Int) {
        try dbPool.read { db in
            let done = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'done'", arguments: [jobID]) ?? 0
            let skipped = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'skipped'", arguments: [jobID]) ?? 0
            let failed = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'failed'", arguments: [jobID]) ?? 0
            let inProg = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'inProgress'", arguments: [jobID]) ?? 0
            let pending = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'pending'", arguments: [jobID]) ?? 0
            return (done, skipped, failed, inProg, pending)
        }
    }

    /// Resets all `failed` items of a maintenance job back to `pending` so the user can retry cleanly.
    @discardableResult
    public func retryFailedMaintenanceItems(jobID: String = MaintenanceJobRecord.activeJobID) throws -> Int {
        try dbPool.write { db in
            let now = Int64(Date().timeIntervalSince1970)
            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM maintenance_job_items WHERE job_id = ? AND status = 'failed'",
                arguments: [jobID]
            ) ?? 0
            guard count > 0 else { return 0 }
            try db.execute(
                sql: "UPDATE maintenance_job_items SET status = 'pending', error_message = NULL, updated_at = ? WHERE job_id = ? AND status = 'failed'",
                arguments: [now, jobID]
            )
            try db.execute(
                sql: "UPDATE maintenance_jobs SET failed_files = 0, last_error = NULL, updated_at = ? WHERE id = ?",
                arguments: [now, jobID]
            )
            return count
        }
    }

    /// Finds encrypted files in `storageChatID` that were uploaded/added AFTER a key-rotation job started
    /// (e.g. while paused) and therefore were not yet included in `maintenance_job_items`, enqueuing them cleanly.
    @discardableResult
    public func enqueueUnqueuedEncryptedFilesForRotation(
        jobID: String = MaintenanceJobRecord.activeJobID,
        storageChatID: Int64
    ) throws -> Int {
        try dbPool.write { db in
            let missed = try FileRecord.fetchAll(
                db,
                sql: """
                SELECT f.* FROM files f
                WHERE f.storage_chat_id = ?
                  AND f.deleted_at IS NULL
                  AND f.is_encrypted = 1
                  AND EXISTS (SELECT 1 FROM chunks c WHERE c.file_id = f.id)
                  AND NOT EXISTS (
                      SELECT 1 FROM maintenance_job_items i
                      WHERE i.job_id = ? AND i.file_id = f.id
                  )
                ORDER BY f.size ASC
                """,
                arguments: [storageChatID, jobID]
            )
            guard !missed.isEmpty else { return 0 }
            let now = Int64(Date().timeIntervalSince1970)
            var addedBytes: Int64 = 0
            for f in missed {
                try db.execute(
                    sql: """
                    INSERT OR IGNORE INTO maintenance_job_items (
                        job_id, file_id, file_name, file_size, status, error_message, updated_at
                    ) VALUES (?, ?, ?, ?, 'pending', NULL, ?)
                    """,
                    arguments: [jobID, f.id, f.name, f.size, now]
                )
                addedBytes += f.size
            }
            try db.execute(
                sql: """
                UPDATE maintenance_jobs
                SET total_files = total_files + ?, total_bytes = total_bytes + ?, updated_at = ?
                WHERE id = ?
                """,
                arguments: [missed.count, addedBytes, now, jobID]
            )
            return missed.count
        }
    }
}

