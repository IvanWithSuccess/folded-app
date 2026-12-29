import Foundation
import GRDB
import UniformTypeIdentifiers

public enum FileCategory: String, CaseIterable, Sendable, Identifiable {
    case all
    case recent
    case media
    case documents
    case starred
    case trash

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return L10n.tr("records.category.all")
        case .recent: return L10n.tr("records.category.recent")
        case .media: return L10n.tr("records.category.media")
        case .documents: return L10n.tr("records.category.documents")
        case .starred: return L10n.tr("records.category.starred")
        case .trash: return L10n.tr("records.category.trash")
        }
    }

    public var systemImage: String {
        switch self {
        case .all: return "folder"
        case .recent: return "clock"
        case .media: return "photo.on.rectangle.angled"
        case .documents: return "doc.text"
        case .starred: return "star"
        case .trash: return "trash"
        }
    }
}

public struct FolderRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Identifiable, Hashable {
    public static let databaseTableName = "folders"

    public var id: String
    public var name: String
    public var parentID: String?
    public var isStarred: Bool
    public var deletedAt: Int64?
    public var createdAt: Int64
    public var updatedAt: Int64
    public var changeSeq: Int64

    public enum CodingKeys: String, CodingKey {
        case id, name
        case parentID = "parent_id"
        case isStarred = "is_starred"
        case deletedAt = "deleted_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case changeSeq = "change_seq"
    }

    public init(
        id: String = UUID().uuidString,
        name: String,
        parentID: String? = nil,
        isStarred: Bool = false,
        deletedAt: Int64? = nil,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970),
        changeSeq: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.isStarred = isStarred
        self.deletedAt = deletedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.changeSeq = changeSeq
    }
}

public struct FileRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Identifiable, Hashable {
    public static let databaseTableName = "files"

    public var id: String
    public var name: String
    public var mimeType: String?
    public var size: Int64
    public var chunkSize: Int64
    public var sha256: String?
    public var folderID: String?
    public var storageChatID: Int64
    public var isEncrypted: Bool
    public var encryptionVersion: Int
    public var fileSaltHex: String?
    public var isExternal: Bool
    public var isStarred: Bool
    public var isCurrentVersion: Bool
    public var versionOf: String?
    public var versionNumber: Int
    public var deletedAt: Int64?
    public var createdAt: Int64
    public var updatedAt: Int64
    public var changeSeq: Int64

    public enum CodingKeys: String, CodingKey {
        case id, name, size, sha256
        case mimeType = "mime_type"
        case chunkSize = "chunk_size"
        case folderID = "folder_id"
        case storageChatID = "storage_chat_id"
        case isEncrypted = "is_encrypted"
        case encryptionVersion = "encryption_version"
        case fileSaltHex = "file_salt_hex"
        case isExternal = "is_external"
        case isStarred = "is_starred"
        case isCurrentVersion = "is_current_version"
        case versionOf = "version_of"
        case versionNumber = "version_number"
        case deletedAt = "deleted_at"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case changeSeq = "change_seq"
    }

    public init(
        id: String = UUID().uuidString,
        name: String,
        mimeType: String? = nil,
        size: Int64,
        chunkSize: Int64,
        sha256: String? = nil,
        folderID: String? = nil,
        storageChatID: Int64,
        isEncrypted: Bool = false,
        encryptionVersion: Int = 0,
        fileSaltHex: String? = nil,
        isExternal: Bool = false,
        isStarred: Bool = false,
        isCurrentVersion: Bool = true,
        versionOf: String? = nil,
        versionNumber: Int = 1,
        deletedAt: Int64? = nil,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970),
        changeSeq: Int64 = 0
    ) {
        self.id = id
        self.name = name
        self.mimeType = mimeType ?? Self.inferMimeType(from: name)
        self.size = size
        self.chunkSize = chunkSize
        self.sha256 = sha256
        self.folderID = folderID
        self.storageChatID = storageChatID
        self.isEncrypted = isEncrypted
        self.encryptionVersion = encryptionVersion
        self.fileSaltHex = fileSaltHex
        self.isExternal = isExternal
        self.isStarred = isStarred
        self.isCurrentVersion = isCurrentVersion
        self.versionOf = versionOf
        self.versionNumber = versionNumber
        self.deletedAt = deletedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.changeSeq = changeSeq
    }

    public var resolvedUTType: UTType {
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext) {
            return ut
        }
        if let mimeType, let ut = UTType(mimeType: mimeType) {
            return ut
        }
        return .data
    }

    public var isMedia: Bool {
        let ut = resolvedUTType
        return ut.conforms(to: .image) || ut.conforms(to: .movie) || ut.conforms(to: .video) || ut.conforms(to: .audio)
    }

    public var isVideo: Bool {
        let ut = resolvedUTType
        return ut.conforms(to: .movie) || ut.conforms(to: .video)
    }

    public var isImage: Bool {
        resolvedUTType.conforms(to: .image)
    }

    /// Canonical version-family identifier (`versionOf ?? id`) so every version (`v1`, `v2`, `v3`)
    /// shares a single stable `NSFileProviderItemIdentifier` in macOS Finder.
    public var canonicalRootID: String {
        versionOf ?? id
    }

    public var isPDF: Bool {
        resolvedUTType.conforms(to: .pdf)
    }

    public static func inferMimeType(from fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension
        if !ext.isEmpty, let mime = UTType(filenameExtension: ext)?.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }
}

public struct ChunkRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "chunks"

    public var fileID: String
    public var chunkID: String
    public var chatID: Int64
    public var messageID: Int64
    public var tdFileID: String?
    public var partIndex: Int
    public var plainSize: Int64
    public var storedSize: Int64
    public var sha256: String?

    public enum CodingKeys: String, CodingKey {
        case fileID = "file_id"
        case chunkID = "chunk_id"
        case chatID = "chat_id"
        case messageID = "message_id"
        case tdFileID = "td_file_id"
        case partIndex = "part_index"
        case plainSize = "plain_size"
        case storedSize = "stored_size"
        case sha256
    }

    public init(
        fileID: String,
        chunkID: String = UUID().uuidString,
        chatID: Int64,
        messageID: Int64,
        tdFileID: String? = nil,
        partIndex: Int,
        plainSize: Int64,
        storedSize: Int64,
        sha256: String? = nil
    ) {
        self.fileID = fileID
        self.chunkID = chunkID
        self.chatID = chatID
        self.messageID = messageID
        self.tdFileID = tdFileID
        self.partIndex = partIndex
        self.plainSize = plainSize
        self.storedSize = storedSize
        self.sha256 = sha256
    }
}

public struct NoteRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Identifiable, Hashable {
    public static let databaseTableName = "notes"

    public var id: String
    public var chatID: Int64
    public var messageID: Int64
    public var title: String
    public var content: String
    public var isPinned: Bool
    public var createdAt: Int64
    public var updatedAt: Int64

    public enum CodingKeys: String, CodingKey {
        case id, title, content
        case chatID = "chat_id"
        case messageID = "message_id"
        case isPinned = "is_pinned"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String = UUID().uuidString,
        chatID: Int64,
        messageID: Int64,
        title: String,
        content: String,
        isPinned: Bool = false,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.id = id
        self.chatID = chatID
        self.messageID = messageID
        self.title = title
        self.content = content
        self.isPinned = isPinned
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        chatID = try c.decode(Int64.self, forKey: .chatID)
        messageID = try c.decode(Int64.self, forKey: .messageID)
        title = try c.decode(String.self, forKey: .title)
        content = try c.decode(String.self, forKey: .content)
        isPinned = (try? c.decodeIfPresent(Bool.self, forKey: .isPinned)) ?? false
        createdAt = try c.decode(Int64.self, forKey: .createdAt)
        updatedAt = try c.decode(Int64.self, forKey: .updatedAt)
    }
}

public struct NoteAttachmentRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "note_attachments"

    public var noteID: String
    public var fileID: String

    public enum CodingKeys: String, CodingKey {
        case noteID = "note_id"
        case fileID = "file_id"
    }

    public init(noteID: String, fileID: String) {
        self.noteID = noteID
        self.fileID = fileID
    }
}

public enum MirrorSyncMode: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case twoWay
    case uploadOnly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .twoWay: return L10n.tr("mirror.mode.twoWay")
        case .uploadOnly: return L10n.tr("mirror.mode.uploadOnly")
        }
    }

    public var shortLabel: String {
        switch self {
        case .twoWay: return L10n.tr("mirror.mode.twoWayShort")
        case .uploadOnly: return L10n.tr("mirror.mode.uploadOnlyShort")
        }
    }

    public var systemImage: String {
        switch self {
        case .twoWay: return "arrow.left.arrow.right"
        case .uploadOnly: return "arrow.up.to.line"
        }
    }
}

public struct MirrorRuleRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Identifiable, Hashable {
    public static let databaseTableName = "mirror_rules"

    public var id: String
    public var localPath: String
    public var remoteFolderID: String
    public var syncMode: MirrorSyncMode
    public var keepHistory: Bool
    public var ignorePatterns: String
    public var enabled: Bool
    public var lastSyncAt: Int64?

    public enum CodingKeys: String, CodingKey {
        case id, enabled
        case localPath = "local_path"
        case remoteFolderID = "remote_folder_id"
        case syncMode = "sync_mode"
        case keepHistory = "keep_history"
        case ignorePatterns = "ignore_patterns"
        case lastSyncAt = "last_sync_at"
    }

    public init(
        id: String = UUID().uuidString,
        localPath: String,
        remoteFolderID: String,
        syncMode: MirrorSyncMode = .twoWay,
        keepHistory: Bool = true,
        ignorePatterns: String = ".DS_Store,.git,node_modules,*.tmp,*.swp",
        enabled: Bool = true,
        lastSyncAt: Int64? = nil
    ) {
        self.id = id
        self.localPath = localPath
        self.remoteFolderID = remoteFolderID
        self.syncMode = syncMode
        self.keepHistory = keepHistory
        self.ignorePatterns = ignorePatterns
        self.enabled = enabled
        self.lastSyncAt = lastSyncAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        localPath = try c.decode(String.self, forKey: .localPath)
        remoteFolderID = try c.decode(String.self, forKey: .remoteFolderID)
        syncMode = (try? c.decodeIfPresent(MirrorSyncMode.self, forKey: .syncMode)) ?? .twoWay
        keepHistory = try c.decode(Bool.self, forKey: .keepHistory)
        ignorePatterns = try c.decode(String.self, forKey: .ignorePatterns)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        lastSyncAt = try c.decodeIfPresent(Int64.self, forKey: .lastSyncAt)
    }

    public var parsedIgnorePatterns: [String] {
        ignorePatterns
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

public struct MirrorFileStateRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "mirror_file_state"

    public var ruleID: String
    public var relPath: String
    public var lastSHA256: String?
    public var lastFileID: String?
    public var lastSyncedAt: Int64
    public var lastLocalSize: Int64?
    public var lastLocalMtime: Double?

    public enum CodingKeys: String, CodingKey {
        case ruleID = "rule_id"
        case relPath = "rel_path"
        case lastSHA256 = "last_sha256"
        case lastFileID = "last_file_id"
        case lastSyncedAt = "last_synced_at"
        case lastLocalSize = "last_local_size"
        case lastLocalMtime = "last_local_mtime"
    }

    public init(
        ruleID: String,
        relPath: String,
        lastSHA256: String?,
        lastFileID: String?,
        lastSyncedAt: Int64 = Int64(Date().timeIntervalSince1970),
        lastLocalSize: Int64? = nil,
        lastLocalMtime: Double? = nil
    ) {
        self.ruleID = ruleID
        self.relPath = relPath
        self.lastSHA256 = lastSHA256
        self.lastFileID = lastFileID
        self.lastSyncedAt = lastSyncedAt
        self.lastLocalSize = lastLocalSize
        self.lastLocalMtime = lastLocalMtime
    }
}

public struct FileCacheRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Hashable {
    public static let databaseTableName = "file_cache"

    public var fileID: String
    public var pathOnDisk: String
    public var sizeBytes: Int64
    public var lastAccessedAt: Int64

    public enum CodingKeys: String, CodingKey {
        case fileID = "file_id"
        case pathOnDisk = "path_on_disk"
        case sizeBytes = "size_bytes"
        case lastAccessedAt = "last_accessed_at"
    }

    public init(
        fileID: String,
        pathOnDisk: String,
        sizeBytes: Int64,
        lastAccessedAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.fileID = fileID
        self.pathOnDisk = pathOnDisk
        self.sizeBytes = sizeBytes
        self.lastAccessedAt = lastAccessedAt
    }
}

public struct ActivityLogRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Identifiable, Hashable {
    public static let databaseTableName = "activity_log"

    public var id: String
    public var itemID: String
    public var itemName: String
    public var itemType: String
    public var actionType: String
    public var details: String?
    public var timestamp: Int64

    public enum CodingKeys: String, CodingKey {
        case id, details, timestamp
        case itemID = "item_id"
        case itemName = "item_name"
        case itemType = "item_type"
        case actionType = "action_type"
    }

    public init(
        id: String = UUID().uuidString,
        itemID: String,
        itemName: String,
        itemType: String,
        actionType: String,
        details: String? = nil,
        timestamp: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.id = id
        self.itemID = itemID
        self.itemName = itemName
        self.itemType = itemType
        self.actionType = actionType
        self.details = details
        self.timestamp = timestamp
    }
}

public struct SearchResultItem: Sendable, Identifiable, Hashable {
    public enum EntityType: String, Sendable {
        case file
        case folder
        case note
    }

    public let entityID: String
    public let entityType: EntityType
    public let title: String
    public let snippet: String

    public var id: String { "\(entityType.rawValue):\(entityID)" }

    public init(entityID: String, entityType: EntityType, title: String, snippet: String) {
        self.entityID = entityID
        self.entityType = entityType
        self.title = title
        self.snippet = snippet
    }
}

public struct StorageStats: Sendable, Equatable {
    public let totalFiles: Int
    public let totalFolders: Int
    public let totalCloudBytes: Int64
    public let cachedFiles: Int
    public let cachedBytes: Int64

    public init(
        totalFiles: Int,
        totalFolders: Int,
        totalCloudBytes: Int64,
        cachedFiles: Int,
        cachedBytes: Int64
    ) {
        self.totalFiles = totalFiles
        self.totalFolders = totalFolders
        self.totalCloudBytes = totalCloudBytes
        self.cachedFiles = cachedFiles
        self.cachedBytes = cachedBytes
    }
}

/// Tombstone recorded when a file or folder is permanently deleted (Trash emptied),
/// preventing resurrected "zombie" entries across multiple Macs sharing the same Storage Hub.
public struct FoldedDeletionTombstone: Codable, FetchableRecord, PersistableRecord, Sendable, Equatable, Hashable {
    public static let databaseTableName = "deletion_tombstones"

    public var entityID: String
    public var entityType: String // "file" or "folder"
    public var storageChatID: Int64
    public var deletedAt: Int64
    public var changeSeq: Int64

    public enum CodingKeys: String, CodingKey {
        case entityID = "entity_id"
        case entityType = "entity_type"
        case storageChatID = "storage_chat_id"
        case deletedAt = "deleted_at"
        case changeSeq = "change_seq"
    }

    public init(
        entityID: String,
        entityType: String,
        storageChatID: Int64 = 0,
        deletedAt: Int64 = Int64(Date().timeIntervalSince1970),
        changeSeq: Int64 = 0
    ) {
        self.entityID = entityID
        self.entityType = entityType
        self.storageChatID = storageChatID
        self.deletedAt = deletedAt
        self.changeSeq = changeSeq
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.entityID = try c.decode(String.self, forKey: .entityID)
        self.entityType = try c.decode(String.self, forKey: .entityType)
        self.storageChatID = try c.decodeIfPresent(Int64.self, forKey: .storageChatID) ?? 0
        self.deletedAt = try c.decode(Int64.self, forKey: .deletedAt)
        self.changeSeq = try c.decodeIfPresent(Int64.self, forKey: .changeSeq) ?? 0
    }
}

