import Compression
import CryptoKit
import Foundation

// MARK: - Current Manifest Format (v2)

public struct FoldedManifestV2: Codable, Sendable, Equatable {
    public static let currentVersion = 2
    public static let hashtag = "#folded_manifest_v2"
    public static let fileName = "folded_manifest_v2.json.zlib"
    public static let encryptedFileName = "folded_manifest_v2.json.zlib.enc"

    public let version: Int
    public let updatedAt: Int64
    public let storageChatID: Int64
    public let folders: [FolderRecord]
    public let files: [FileRecord]
    public let chunks: [ChunkRecord]
    public let notes: [NoteRecord]
    public let noteAttachments: [NoteAttachmentRecord]
    public let tombstones: [FoldedDeletionTombstone]

    public enum CodingKeys: String, CodingKey {
        case version, updatedAt, storageChatID, folders, files, chunks, notes, noteAttachments, tombstones
    }

    public init(
        version: Int = currentVersion,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970),
        storageChatID: Int64,
        folders: [FolderRecord],
        files: [FileRecord],
        chunks: [ChunkRecord],
        notes: [NoteRecord],
        noteAttachments: [NoteAttachmentRecord],
        tombstones: [FoldedDeletionTombstone] = []
    ) {
        self.version = version
        self.updatedAt = updatedAt
        self.storageChatID = storageChatID
        self.folders = folders
        self.files = files
        self.chunks = chunks
        self.notes = notes
        self.noteAttachments = noteAttachments
        self.tombstones = tombstones
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decode(Int.self, forKey: .version)
        self.updatedAt = try c.decode(Int64.self, forKey: .updatedAt)
        self.storageChatID = try c.decode(Int64.self, forKey: .storageChatID)
        self.folders = try c.decode([FolderRecord].self, forKey: .folders)
        self.files = try c.decode([FileRecord].self, forKey: .files)
        self.chunks = try c.decode([ChunkRecord].self, forKey: .chunks)
        self.notes = try c.decode([NoteRecord].self, forKey: .notes)
        self.noteAttachments = try c.decode([NoteAttachmentRecord].self, forKey: .noteAttachments)
        self.tombstones = try c.decodeIfPresent([FoldedDeletionTombstone].self, forKey: .tombstones) ?? []
    }
}

// MARK: - Legacy Manifest Format (v1 — Rust / grammers MTProto app)

public struct FoldedManifestV1: Codable, Sendable, Equatable {
    public static let legacyVersion = 1
    public static let hashtag = "#folded_manifest"
    public static let fileName = "manifest.json"

    public let version: Int
    public let folders: [V1FolderInfo]
    public let files: [V1FileManifest]
    public let noteAttachments: [String: [String]]
    public let updatedAt: Int64

    public enum CodingKeys: String, CodingKey {
        case version, folders, files
        case noteAttachments = "note_attachments"
        case updatedAt = "updated_at"
    }

    public init(
        version: Int = legacyVersion,
        folders: [V1FolderInfo],
        files: [V1FileManifest],
        noteAttachments: [String: [String]] = [:],
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.version = version
        self.folders = folders
        self.files = files
        self.noteAttachments = noteAttachments
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.legacyVersion
        self.folders = try c.decodeIfPresent([V1FolderInfo].self, forKey: .folders) ?? []
        self.files = try c.decodeIfPresent([V1FileManifest].self, forKey: .files) ?? []
        self.noteAttachments = try c.decodeIfPresent([String: [String]].self, forKey: .noteAttachments) ?? [:]
        self.updatedAt = try c.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? Int64(Date().timeIntervalSince1970)
    }
}

public struct V1FolderInfo: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let parentID: String?
    public let accountID: String?
    public let isStarred: Bool
    public let isManaged: Bool
    public let createdAt: Int64

    public enum CodingKeys: String, CodingKey {
        case id, name
        case parentID = "parent_id"
        case accountID = "account_id"
        case isStarred = "is_starred"
        case isManaged = "is_managed"
        case createdAt = "created_at"
    }

    public init(
        id: String,
        name: String,
        parentID: String? = nil,
        accountID: String? = nil,
        isStarred: Bool = false,
        isManaged: Bool = false,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.id = id
        self.name = name
        self.parentID = parentID
        self.accountID = accountID
        self.isStarred = isStarred
        self.isManaged = isManaged
        self.createdAt = createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.parentID = try c.decodeIfPresent(String.self, forKey: .parentID)
        self.accountID = try c.decodeIfPresent(String.self, forKey: .accountID)
        self.isStarred = try c.decodeIfPresent(Bool.self, forKey: .isStarred) ?? false
        self.isManaged = try c.decodeIfPresent(Bool.self, forKey: .isManaged) ?? false
        self.createdAt = try c.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
    }
}

public struct V1ChunkMeta: Codable, Sendable, Equatable {
    public let chunkID: String
    public let accountID: String
    public let partIndex: Int
    public let messageID: Int64
    public let sizeBytes: Int64

    public enum CodingKeys: String, CodingKey {
        case chunkID = "chunk_id"
        case accountID = "account_id"
        case partIndex = "part_index"
        case messageID = "message_id"
        case sizeBytes = "size_bytes"
    }

    public init(
        chunkID: String,
        accountID: String = "",
        partIndex: Int,
        messageID: Int64,
        sizeBytes: Int64
    ) {
        self.chunkID = chunkID
        self.accountID = accountID
        self.partIndex = partIndex
        self.messageID = messageID
        self.sizeBytes = sizeBytes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.chunkID = try c.decodeIfPresent(String.self, forKey: .chunkID) ?? UUID().uuidString
        self.accountID = try c.decodeIfPresent(String.self, forKey: .accountID) ?? ""
        self.partIndex = try c.decodeIfPresent(Int.self, forKey: .partIndex) ?? 0
        self.messageID = try c.decode(Int64.self, forKey: .messageID)
        self.sizeBytes = Int64(clamping: try c.decodeIfPresent(UInt64.self, forKey: .sizeBytes) ?? 0)
    }
}

public struct V1FileManifest: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let totalSize: Int64
    public let chunkSize: Int64
    public let chunks: [V1ChunkMeta]
    public let folderID: String?
    public let accountID: String?
    public let storageHubID: Int64?
    public let storageHubAccessHash: Int64?
    public let isExternal: Bool
    public let isStarred: Bool
    public let createdAt: Int64
    public let isCurrentVersion: Bool
    public let versionOf: String?
    public let versionNumber: Int
    public let deletedAt: Int64?

    public enum CodingKeys: String, CodingKey {
        case id, name, chunks
        case totalSize = "total_size"
        case chunkSize = "chunk_size"
        case folderID = "folder_id"
        case accountID = "account_id"
        case storageHubID = "storage_hub_id"
        case storageHubAccessHash = "storage_hub_access_hash"
        case isExternal = "is_external"
        case isStarred = "is_starred"
        case createdAt = "created_at"
        case isCurrentVersion = "is_current_version"
        case versionOf = "version_of"
        case versionNumber = "version_number"
        case deletedAt = "deleted_at"
    }

    public init(
        id: String,
        name: String,
        totalSize: Int64,
        chunkSize: Int64,
        chunks: [V1ChunkMeta],
        folderID: String? = nil,
        accountID: String? = nil,
        storageHubID: Int64? = nil,
        storageHubAccessHash: Int64? = nil,
        isExternal: Bool = false,
        isStarred: Bool = false,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970),
        isCurrentVersion: Bool = true,
        versionOf: String? = nil,
        versionNumber: Int = 1,
        deletedAt: Int64? = nil
    ) {
        self.id = id
        self.name = name
        self.totalSize = totalSize
        self.chunkSize = chunkSize
        self.chunks = chunks
        self.folderID = folderID
        self.accountID = accountID
        self.storageHubID = storageHubID
        self.storageHubAccessHash = storageHubAccessHash
        self.isExternal = isExternal
        self.isStarred = isStarred
        self.createdAt = createdAt
        self.isCurrentVersion = isCurrentVersion
        self.versionOf = versionOf
        self.versionNumber = versionNumber
        self.deletedAt = deletedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.totalSize = Int64(clamping: try c.decodeIfPresent(UInt64.self, forKey: .totalSize) ?? 0)
        self.chunkSize = Int64(clamping: try c.decodeIfPresent(UInt64.self, forKey: .chunkSize) ?? 0)
        self.chunks = try c.decodeIfPresent([V1ChunkMeta].self, forKey: .chunks) ?? []
        self.folderID = try c.decodeIfPresent(String.self, forKey: .folderID)
        self.accountID = try c.decodeIfPresent(String.self, forKey: .accountID)
        self.storageHubID = try c.decodeIfPresent(Int64.self, forKey: .storageHubID)
        self.storageHubAccessHash = try c.decodeIfPresent(Int64.self, forKey: .storageHubAccessHash)
        self.isExternal = try c.decodeIfPresent(Bool.self, forKey: .isExternal) ?? false
        self.isStarred = try c.decodeIfPresent(Bool.self, forKey: .isStarred) ?? false
        self.createdAt = try c.decodeIfPresent(Int64.self, forKey: .createdAt) ?? 0
        self.isCurrentVersion = try c.decodeIfPresent(Bool.self, forKey: .isCurrentVersion) ?? true
        self.versionOf = try c.decodeIfPresent(String.self, forKey: .versionOf)
        self.versionNumber = try c.decodeIfPresent(Int.self, forKey: .versionNumber) ?? 1
        self.deletedAt = try c.decodeIfPresent(Int64.self, forKey: .deletedAt)
    }
}

// MARK: - V1 -> V2 Migration Engine

public enum ManifestMigrator {
    /// TDLib shifts raw MTProto 32-bit server message IDs left by 20 bits (`tdlibID = mtprotoID << 20`).
    /// For positive unshifted MTProto IDs (`1 ..< 2^31`), returns `mtprotoID << 20`.
    /// For values already shifted (`>= 2^20` and multiple of `2^20`, or `>= 2^31`), keeps as-is if `alreadyShiftedAllowed`.
    public static func convertMTProtoMessageIDToTDLib(_ mtprotoID: Int64) -> Int64 {
        guard mtprotoID > 0 else { return 0 }
        // Raw MTProto server message IDs in Telegram are 32-bit signed integers (< 2^31).
        if mtprotoID <= Int64(Int32.max) {
            return mtprotoID << 20
        }
        return mtprotoID
    }

    /// Converts a v1 `storage_hub_id` (raw MTProto channel ID or nil for Saved Messages) into a TDLib `chat_id`.
    /// - `nil` or `0` -> `savedMessagesChatID` (PeerSelf in v1)
    /// - Positive channel ID `C` -> `-1_000_000_000_000 - C` (TDLib/Bot API supergroup chat ID)
    /// - Negative ID -> already in TDLib/Bot API format (preserved verbatim)
    public static func convertV1ChatIDToTDLib(storageHubID: Int64?, savedMessagesChatID: Int64) -> Int64 {
        guard let hubID = storageHubID, hubID != 0 else {
            return savedMessagesChatID
        }
        if hubID < 0 {
            return hubID
        }
        return -1_000_000_000_000 - hubID
    }

    public static func normalizeOptionalID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public static func isLegacyJunkExternalFile(name: String, isExternal: Bool) -> Bool {
        guard isExternal else { return false }
        return name.hasPrefix("FOLDED_")
            || name.hasPrefix("FOLDED-")
            || name.hasPrefix("commit-")
            || name.hasPrefix("folded_manifest")
            || name == FoldedManifestV1.fileName
    }

    /// Deterministically converts a legacy v1 manifest (Rust/grammers) into a valid v2 manifest (Swift/TDLib),
    /// preserving folder structure, versions, trash state, starred flags, and remapping MTProto IDs to TDLib IDs.
    public static func migrateV1ToV2(
        _ v1: FoldedManifestV1,
        savedMessagesChatID: Int64,
        targetStorageChatID: Int64? = nil
    ) -> FoldedManifestV2 {
        let effectiveStorageChat = (targetStorageChatID ?? 0) != 0 ? targetStorageChatID! : savedMessagesChatID

        // 1. Deduplicate & convert folders
        var seenFolderIDs = Set<String>()
        var folders: [FolderRecord] = []
        folders.reserveCapacity(v1.folders.count)
        for f in v1.folders {
            guard !f.id.isEmpty, seenFolderIDs.insert(f.id).inserted else { continue }
            let cleanParent = normalizeOptionalID(f.parentID)
            let parentWithoutSelfCycle = (cleanParent == f.id) ? nil : cleanParent
            folders.append(FolderRecord(
                id: f.id,
                name: f.name.isEmpty ? "Folder" : f.name,
                parentID: parentWithoutSelfCycle,
                isStarred: f.isStarred,
                deletedAt: nil,
                createdAt: f.createdAt,
                updatedAt: f.createdAt,
                changeSeq: 0
            ))
        }

        // 2. Convert files and flatten/normalize chunks
        var seenFileIDs = Set<String>()
        var files: [FileRecord] = []
        var chunks: [ChunkRecord] = []
        files.reserveCapacity(v1.files.count)

        for vf in v1.files {
            guard !vf.id.isEmpty, seenFileIDs.insert(vf.id).inserted else { continue }
            if isLegacyJunkExternalFile(name: vf.name, isExternal: vf.isExternal) {
                continue
            }

            let fileChatID = convertV1ChatIDToTDLib(
                storageHubID: vf.storageHubID,
                savedMessagesChatID: savedMessagesChatID
            )

            // Sort chunks by partIndex, drop invalid message IDs, deduplicate partIndex, and re-index 0..n-1
            let sortedValidChunks = vf.chunks
                .filter { $0.messageID > 0 }
                .sorted { $0.partIndex < $1.partIndex }

            var seenPartIndices = Set<Int>()
            var uniqueChunks: [V1ChunkMeta] = []
            for ch in sortedValidChunks where seenPartIndices.insert(ch.partIndex).inserted {
                uniqueChunks.append(ch)
            }

            var chunkByteSum: Int64 = 0
            for (normalizedIdx, ch) in uniqueChunks.enumerated() {
                let sz = max(0, ch.sizeBytes)
                chunkByteSum += sz
                chunks.append(ChunkRecord(
                    fileID: vf.id,
                    chunkID: ch.chunkID.isEmpty ? UUID().uuidString : ch.chunkID,
                    chatID: fileChatID,
                    messageID: convertMTProtoMessageIDToTDLib(ch.messageID),
                    tdFileID: nil,
                    partIndex: normalizedIdx,
                    plainSize: sz,
                    storedSize: sz,
                    sha256: nil
                ))
            }

            let resolvedTotalSize = max(max(0, vf.totalSize), chunkByteSum)
            let resolvedChunkSize = vf.chunkSize > 0
                ? vf.chunkSize
                : max(resolvedTotalSize, ChunkConstants.standardMaxChunkBytes)
            let resolvedUpdatedAt = max(vf.createdAt, vf.deletedAt ?? vf.createdAt)

            files.append(FileRecord(
                id: vf.id,
                name: vf.name.isEmpty ? "File-\(vf.id.prefix(8))" : vf.name,
                mimeType: FileRecord.inferMimeType(from: vf.name),
                size: resolvedTotalSize,
                chunkSize: resolvedChunkSize,
                sha256: nil,
                folderID: normalizeOptionalID(vf.folderID),
                storageChatID: fileChatID,
                isEncrypted: false,
                encryptionVersion: 0,
                fileSaltHex: nil,
                isExternal: vf.isExternal,
                isStarred: vf.isStarred,
                isCurrentVersion: vf.isCurrentVersion,
                versionOf: normalizeOptionalID(vf.versionOf),
                versionNumber: max(1, vf.versionNumber),
                deletedAt: vf.deletedAt,
                createdAt: vf.createdAt,
                updatedAt: resolvedUpdatedAt,
                changeSeq: 0
            ))
        }

        // 3. Convert note attachments map (note_id -> [file_id])
        var attachments: [NoteAttachmentRecord] = []
        var seenPairs = Set<String>()
        for (noteID, fileIDs) in v1.noteAttachments {
            guard !noteID.isEmpty else { continue }
            for fid in fileIDs where seenFileIDs.contains(fid) {
                let key = "\(noteID)::\(fid)"
                if seenPairs.insert(key).inserted {
                    attachments.append(NoteAttachmentRecord(noteID: noteID, fileID: fid))
                }
            }
        }

        return FoldedManifestV2(
            version: FoldedManifestV2.currentVersion,
            updatedAt: v1.updatedAt,
            storageChatID: effectiveStorageChat,
            folders: folders,
            files: files,
            chunks: chunks,
            notes: [],
            noteAttachments: attachments
        )
    }
}

// MARK: - Codec (v1 + v2 Unified Decoding)

public enum ManifestDecodeResult: Sendable, Equatable {
    case v2(FoldedManifestV2)
    case migratedFromV1(FoldedManifestV2)

    public var manifest: FoldedManifestV2 {
        switch self {
        case .v2(let m), .migratedFromV1(let m):
            return m
        }
    }

    public var wasMigratedFromV1: Bool {
        if case .migratedFromV1 = self { return true }
        return false
    }
}

public enum ManifestCodecError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedVersion(Int)
    case compressionFailed
    case decompressionFailed
    case manifestTooLarge(limitBytes: Int)
    case encryptedManifestKeyRequired
    case encryptedManifestDecryptionFailed

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let v): return L10n.tr("error.manifest.unsupportedVersion", Int64(v))
        case .compressionFailed: return L10n.tr("error.manifest.compressionFailed")
        case .decompressionFailed: return L10n.tr("error.manifest.decompressionFailed")
        case .manifestTooLarge(let limit): return L10n.tr("error.manifest.tooLarge", Int64(limit / (1024 * 1024)))
        case .encryptedManifestKeyRequired: return L10n.tr("error.manifest.keyRequired")
        case .encryptedManifestDecryptionFailed: return L10n.tr("error.manifest.decryptFailed")
        }
    }
}

private struct ManifestVersionProbe: Decodable {
    let version: Int
}

public enum ManifestCodec {
    /// Hard safety limits defending against zlib decompression bombs (OOM DoS).
    public static let maxCompressedBytes: Int = 16 * 1024 * 1024
    public static let maxDecompressedBytes: Int = 64 * 1024 * 1024

    /// Encrypted manifest binary envelope magic ("FLDM"), version 1, 32-byte salt + AES-256-GCM combined box.
    public static let encryptedMagic: [UInt8] = [0x46, 0x4C, 0x44, 0x4D] // "FLDM"
    public static let encryptedEnvelopeVersion: UInt32 = 1
    private static let manifestHKDFInfo = Data("folded-cloud-manifest-v2-e2ee".utf8)

    public static func isEncryptedEnvelope(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return Array(data.prefix(4)) == encryptedMagic
    }

    public static func encodeCompressed(_ manifest: FoldedManifestV2) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let jsonData = try encoder.encode(manifest)
        do {
            return try (jsonData as NSData).compressed(using: .zlib) as Data
        } catch {
            throw ManifestCodecError.compressionFailed
        }
    }

    /// Encrypts a compressed `FoldedManifestV2` into an authenticated `"FLDM"` AES-256-GCM envelope
    /// bound to `manifest.storageChatID` via AAD so Telegram cannot read filenames or folder trees.
    public static func encodeEncrypted(_ manifest: FoldedManifestV2, masterKey: SymmetricKey) throws -> Data {
        let compressed = try encodeCompressed(manifest)
        let salt = CryptoEngine.generateFileSalt()
        let derivedKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: salt,
            info: manifestHKDFInfo,
            outputByteCount: 32
        )
        let aad = Data("FLDM|v\(encryptedEnvelopeVersion)|\(manifest.storageChatID)".utf8)
        let sealed = try AES.GCM.seal(compressed, using: derivedKey, authenticating: aad)
        guard let combined = sealed.combined else {
            throw ManifestCodecError.compressionFailed
        }

        var out = Data()
        out.reserveCapacity(4 + 4 + salt.count + combined.count)
        out.append(contentsOf: encryptedMagic)
        var verBE = encryptedEnvelopeVersion.bigEndian
        out.append(Data(bytes: &verBE, count: 4))
        out.append(salt)
        out.append(combined)
        return out
    }

    /// Decrypts an `"FLDM"` encrypted manifest envelope using the candidate decryption key ring.
    public static func decodeEncrypted(
        _ data: Data,
        candidateKeys: [SymmetricKey],
        expectedStorageChatID: Int64
    ) throws -> FoldedManifestV2 {
        // Header: 4B magic + 4B version + 32B salt + 12B nonce + 16B tag = 68 bytes minimum
        guard data.count >= 68, isEncryptedEnvelope(data) else {
            throw ManifestCodecError.encryptedManifestDecryptionFailed
        }
        guard data.count <= maxCompressedBytes + 256 else {
            throw ManifestCodecError.manifestTooLarge(limitBytes: maxCompressedBytes)
        }
        let verBytes = data.subdata(in: 4..<8)
        let version = verBytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        guard version == encryptedEnvelopeVersion else {
            throw ManifestCodecError.unsupportedVersion(Int(version))
        }
        guard !candidateKeys.isEmpty else {
            throw ManifestCodecError.encryptedManifestKeyRequired
        }

        let salt = data.subdata(in: 8..<40)
        let combinedBox = data.subdata(in: 40..<data.count)
        let aad = Data("FLDM|v\(version)|\(expectedStorageChatID)".utf8)

        guard let sealedBox = try? AES.GCM.SealedBox(combined: combinedBox) else {
            throw ManifestCodecError.encryptedManifestDecryptionFailed
        }

        for key in candidateKeys {
            let derivedKey = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: key,
                salt: salt,
                info: manifestHKDFInfo,
                outputByteCount: 32
            )
            if let compressedPlain = try? AES.GCM.open(sealedBox, using: derivedKey, authenticating: aad) {
                return try decodeCompressed(compressedPlain)
            }
        }
        throw ManifestCodecError.encryptedManifestDecryptionFailed
    }

    public static func decodeCompressed(_ compressedData: Data) throws -> FoldedManifestV2 {
        let rawData = try decompressIfNeeded(compressedData, maxDecompressedBytes: maxDecompressedBytes)
        let manifest = try JSONDecoder().decode(FoldedManifestV2.self, from: rawData)
        guard manifest.version == FoldedManifestV2.currentVersion else {
            throw ManifestCodecError.unsupportedVersion(manifest.version)
        }
        return manifest
    }

    /// Unified decoder supporting encrypted `FLDM` v2 manifests, plaintext v2 (`folded_manifest_v2.json.zlib`),
    /// and legacy v1 (`manifest.json`), automatically converting v1 manifests and remapping MTProto IDs.
    public static func decodeAny(
        _ data: Data,
        savedMessagesChatID: Int64,
        targetStorageChatID: Int64? = nil,
        candidateKeys: [SymmetricKey] = [],
        maxDecompressedBytes: Int = ManifestCodec.maxDecompressedBytes
    ) throws -> ManifestDecodeResult {
        if isEncryptedEnvelope(data) {
            let chatID = targetStorageChatID ?? savedMessagesChatID
            let decrypted = try decodeEncrypted(
                data,
                candidateKeys: candidateKeys,
                expectedStorageChatID: chatID
            )
            return .v2(decrypted)
        }

        let rawData = try decompressIfNeeded(data, maxDecompressedBytes: maxDecompressedBytes)
        let probe = try JSONDecoder().decode(ManifestVersionProbe.self, from: rawData)

        switch probe.version {
        case FoldedManifestV2.currentVersion:
            let v2 = try JSONDecoder().decode(FoldedManifestV2.self, from: rawData)
            return .v2(v2)
        case FoldedManifestV1.legacyVersion:
            let v1 = try JSONDecoder().decode(FoldedManifestV1.self, from: rawData)
            let migrated = ManifestMigrator.migrateV1ToV2(
                v1,
                savedMessagesChatID: savedMessagesChatID,
                targetStorageChatID: targetStorageChatID
            )
            return .migratedFromV1(migrated)
        default:
            throw ManifestCodecError.unsupportedVersion(probe.version)
        }
    }

    /// Bounded streaming zlib decompression that aborts immediately if output exceeds `maxDecompressedBytes`
    /// (protects against crafted zip-bomb payloads).
    public static func boundedDecompressZlib(_ data: Data, maxOutputBytes: Int = maxDecompressedBytes) throws -> Data {
        guard data.count <= maxCompressedBytes else {
            throw ManifestCodecError.manifestTooLarge(limitBytes: maxCompressedBytes)
        }
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        let dummyPtr = stream.dst_ptr
        defer { dummyPtr.deallocate() }

        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard initStatus != COMPRESSION_STATUS_ERROR else {
            throw ManifestCodecError.decompressionFailed
        }
        defer { compression_stream_destroy(&stream) }

        let chunkCap = 65_536
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkCap)
        defer { dstBuffer.deallocate() }

        var output = Data()
        return try data.withUnsafeBytes { rawSrc -> Data in
            guard let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress else {
                throw ManifestCodecError.decompressionFailed
            }
            stream.src_ptr = srcBase
            stream.src_size = data.count

            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkCap
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkCap - stream.dst_size
                if produced > 0 {
                    if output.count + produced > maxOutputBytes {
                        throw ManifestCodecError.manifestTooLarge(limitBytes: maxOutputBytes)
                    }
                    output.append(dstBuffer, count: produced)
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    continue
                case COMPRESSION_STATUS_END:
                    return output
                default:
                    throw ManifestCodecError.decompressionFailed
                }
            }
        }
    }

    private static func decompressIfNeeded(_ data: Data, maxDecompressedBytes: Int) throws -> Data {
        // Detect plain UTF-8 JSON first (raw DEFLATE can falsely "succeed" with garbage on plain JSON)
        if looksLikeJSONObject(data) {
            guard data.count <= maxDecompressedBytes else {
                throw ManifestCodecError.manifestTooLarge(limitBytes: maxDecompressedBytes)
            }
            return data
        }
        do {
            return try boundedDecompressZlib(data, maxOutputBytes: maxDecompressedBytes)
        } catch let err as ManifestCodecError where err == .manifestTooLarge(limitBytes: maxDecompressedBytes) || err == .manifestTooLarge(limitBytes: maxCompressedBytes) {
            throw err
        } catch {
            // Preserve legacy fallback when caller passed raw non-JSON bytes to let JSONDecoder report error
            return data
        }
    }

    private static func looksLikeJSONObject(_ data: Data) -> Bool {
        var idx = data.startIndex
        // Skip optional UTF-8 BOM (EF BB BF)
        if data.count >= 3,
           data[idx] == 0xEF,
           data[data.index(idx, offsetBy: 1)] == 0xBB,
           data[data.index(idx, offsetBy: 2)] == 0xBF {
            idx = data.index(idx, offsetBy: 3)
        }
        while idx < data.endIndex {
            let b = data[idx]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                idx = data.index(after: idx)
            } else {
                return b == 0x7B // '{'
            }
        }
        return false
    }
}
