import CryptoKit
import Foundation

public enum CryptoEngineError: Error, LocalizedError, Sendable {
    case invalidMagic
    case unsupportedVersion(UInt32)
    case truncatedHeader
    case truncatedBlock(UInt64)
    case authenticationFailed
    case invalidRange
    case invalidSalt

    public var errorDescription: String? {
        switch self {
        case .invalidMagic: return "Некорректная сигнатура зашифрованного чанка (ожидается FLDE)."
        case .unsupportedVersion(let v): return "Неподдерживаемая версия формата шифрования: \(v)."
        case .truncatedHeader: return "Заголовок зашифрованного чанка повреждён."
        case .truncatedBlock(let idx): return "Блок #\(idx) повреждён или усечён."
        case .authenticationFailed: return "Ошибка проверки целостности E2EE (неверный ключ или повреждённые данные)."
        case .invalidRange: return "Запрошенный диапазон байт выходит за пределы чанка."
        case .invalidSalt: return "Некорректная соль шифрования файла."
        }
    }
}

/// Binary header (64 bytes, big-endian) for random-access AES-256-GCM block-encrypted chunks.
/// Layout:
/// [0..<4]   Magic "FLDE"
/// [4..<8]   Version (UInt32 = 1)
/// [8..<12]  Block size in bytes (UInt32, default 1 MiB)
/// [12..<16] Part index (UInt32)
/// [16..<24] Plaintext length of this chunk (UInt64)
/// [24..<56] File salt (32 bytes)
/// [56..<64] Reserved (8 zero bytes)
public struct EncryptedChunkHeader: Sendable, Equatable {
    public static let magic: [UInt8] = [0x46, 0x4C, 0x44, 0x45] // "FLDE"
    public static let currentVersion: UInt32 = 1
    public static let headerSize: Int = 64
    public static let defaultBlockSize: Int = 1_048_576 // 1 MiB
    public static let gcmTagSize: Int = 16

    public let version: UInt32
    public let blockSize: UInt32
    public let partIndex: UInt32
    public let plainLength: UInt64
    public let fileSalt: Data

    public init(
        version: UInt32 = currentVersion,
        blockSize: UInt32 = UInt32(defaultBlockSize),
        partIndex: UInt32,
        plainLength: UInt64,
        fileSalt: Data
    ) throws {
        guard fileSalt.count == 32 else { throw CryptoEngineError.invalidSalt }
        guard blockSize >= 4096 && blockSize <= 64 * 1024 * 1024 else {
            throw CryptoEngineError.truncatedHeader
        }
        self.version = version
        self.blockSize = blockSize
        self.partIndex = partIndex
        self.plainLength = plainLength
        self.fileSalt = fileSalt
    }

    public func serialize() -> Data {
        var data = Data(capacity: Self.headerSize)
        data.append(contentsOf: Self.magic)
        data.appendBigEndian(version)
        data.appendBigEndian(blockSize)
        data.appendBigEndian(partIndex)
        data.appendBigEndian(plainLength)
        data.append(fileSalt)
        data.append(Data(count: 8)) // reserved
        return data
    }

    public static func parse(_ data: Data) throws -> EncryptedChunkHeader {
        guard data.count >= Self.headerSize else { throw CryptoEngineError.truncatedHeader }
        let bytes = [UInt8](data.prefix(Self.headerSize))
        guard Array(bytes[0..<4]) == Self.magic else { throw CryptoEngineError.invalidMagic }
        let version = bytes.readBigEndianUInt32(at: 4)
        guard version == Self.currentVersion else { throw CryptoEngineError.unsupportedVersion(version) }
        let blockSize = bytes.readBigEndianUInt32(at: 8)
        let partIndex = bytes.readBigEndianUInt32(at: 12)
        let plainLength = bytes.readBigEndianUInt64(at: 16)
        let salt = Data(bytes[24..<56])
        return try EncryptedChunkHeader(
            version: version,
            blockSize: blockSize,
            partIndex: partIndex,
            plainLength: plainLength,
            fileSalt: salt
        )
    }

    /// Number of encrypted blocks stored in the chunk.
    public var blockCount: UInt64 {
        guard plainLength > 0 else { return 0 }
        let bs = UInt64(blockSize)
        return (plainLength + bs - 1) / bs
    }

    /// Encrypted size of a specific block (ciphertext + 16-byte GCM tag).
    public func encryptedBlockSize(at blockIndex: UInt64) -> Int {
        let plainBlockLen = plaintextBlockSize(at: blockIndex)
        return plainBlockLen + Self.gcmTagSize
    }

    /// Plaintext size of a specific block.
    public func plaintextBlockSize(at blockIndex: UInt64) -> Int {
        let bs = UInt64(blockSize)
        let start = blockIndex * bs
        let remaining = plainLength > start ? plainLength - start : 0
        return Int(min(bs, remaining))
    }

    /// Total stored byte size on Telegram (header + all encrypted blocks + tags).
    public var totalEncryptedSize: UInt64 {
        UInt64(Self.headerSize) + plainLength + (blockCount * UInt64(Self.gcmTagSize))
    }

    /// File offset in the encrypted chunk where `blockIndex` starts.
    public func encryptedOffset(forBlock blockIndex: UInt64) -> UInt64 {
        UInt64(Self.headerSize) + blockIndex * (UInt64(blockSize) + UInt64(Self.gcmTagSize))
    }
}

public struct EncryptedRangeMapping: Sendable, Equatable {
    public let firstBlockIndex: UInt64
    public let lastBlockIndex: UInt64
    public let encryptedOffset: UInt64
    public let encryptedLength: UInt64
    public let leadingTrimBytes: Int
    public let requestedPlainLength: Int
}

public enum CryptoEngine {
    public static func generateRandomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    public static func generateMasterKey() -> SymmetricKey {
        SymmetricKey(size: .bits256)
    }

    public static func generateFileSalt() -> Data {
        generateRandomBytes(count: 32)
    }

    /// Derives a unique per-chunk 256-bit key using HKDF-SHA256.
    public static func deriveChunkKey(masterKey: SymmetricKey, fileSalt: Data, partIndex: UInt32) -> SymmetricKey {
        let info = Data("folded-cloud-chunk-\(partIndex)".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: fileSalt,
            info: info,
            outputByteCount: 32
        )
    }

    /// Deterministic 12-byte AES-GCM nonce: [partIndex: UInt32 BE][blockIndex: UInt64 BE].
    /// Unique per (chunkKey, blockIndex) because chunkKey is unique per (fileSalt, partIndex).
    public static func makeNonce(partIndex: UInt32, blockIndex: UInt64) throws -> AES.GCM.Nonce {
        var raw = Data(capacity: 12)
        raw.appendBigEndian(partIndex)
        raw.appendBigEndian(blockIndex)
        return try AES.GCM.Nonce(data: raw)
    }

    /// Streams a slice of `inputURL` into an encrypted `FLDE` chunk file at `outputURL` using constant O(blockSize) memory.
    /// Returns stored size and SHA-256 hex of the encrypted output.
    public static func encryptChunkSlice(
        inputURL: URL,
        plainOffset: UInt64,
        plainLength: UInt64,
        outputURL: URL,
        masterKey: SymmetricKey,
        fileSalt: Data,
        partIndex: UInt32,
        blockSize: Int = EncryptedChunkHeader.defaultBlockSize
    ) throws -> (storedSize: Int64, encryptedSHA256: String, plainSHA256: String) {
        let header = try EncryptedChunkHeader(
            blockSize: UInt32(blockSize),
            partIndex: partIndex,
            plainLength: plainLength,
            fileSalt: fileSalt
        )
        let chunkKey = deriveChunkKey(masterKey: masterKey, fileSalt: fileSalt, partIndex: partIndex)

        let reader = try FileHandle(forReadingFrom: inputURL)
        defer { try? reader.close() }
        try reader.seek(toOffset: plainOffset)

        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: outputURL)
        defer { try? writer.close() }

        var encHasher = SHA256()
        var plainHasher = SHA256()

        let headerData = header.serialize()
        try writer.write(contentsOf: headerData)
        encHasher.update(data: headerData)

        var remaining = plainLength
        var blockIndex: UInt64 = 0
        var writtenBytes = Int64(headerData.count)

        while remaining > 0 {
            let toRead = Int(min(UInt64(blockSize), remaining))
            guard let plainBlock = try reader.read(upToCount: toRead), !plainBlock.isEmpty else {
                break
            }
            plainHasher.update(data: plainBlock)

            let nonce = try makeNonce(partIndex: partIndex, blockIndex: blockIndex)
            let sealed = try AES.GCM.seal(plainBlock, using: chunkKey, nonce: nonce)

            try writer.write(contentsOf: sealed.ciphertext)
            try writer.write(contentsOf: sealed.tag)

            encHasher.update(data: sealed.ciphertext)
            encHasher.update(data: sealed.tag)

            writtenBytes += Int64(sealed.ciphertext.count + sealed.tag.count)
            remaining -= UInt64(plainBlock.count)
            blockIndex += 1
        }

        let encDigest = encHasher.finalize().hexString
        let plainDigest = plainHasher.finalize().hexString
        return (writtenBytes, encDigest, plainDigest)
    }

    /// Streams decryption of an encrypted `FLDE` chunk file directly into `outputHandle`.
    public static func decryptChunkFile(
        encryptedURL: URL,
        into outputHandle: FileHandle,
        masterKey: SymmetricKey
    ) throws -> UInt64 {
        let reader = try FileHandle(forReadingFrom: encryptedURL)
        defer { try? reader.close() }

        guard let headerBytes = try reader.read(upToCount: EncryptedChunkHeader.headerSize),
              headerBytes.count == EncryptedChunkHeader.headerSize else {
            throw CryptoEngineError.truncatedHeader
        }
        let header = try EncryptedChunkHeader.parse(headerBytes)

        // Verify exact encrypted file length against header (prevents silent block-truncation or trailing garbage injection)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: encryptedURL.path),
           let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
           fileSize != header.totalEncryptedSize {
            throw CryptoEngineError.truncatedBlock(header.blockCount)
        }

        let chunkKey = deriveChunkKey(masterKey: masterKey, fileSalt: header.fileSalt, partIndex: header.partIndex)

        var totalDecrypted: UInt64 = 0
        for blockIndex in 0..<header.blockCount {
            let expectedCipherLen = header.plaintextBlockSize(at: blockIndex)
            let expectedTotalLen = expectedCipherLen + EncryptedChunkHeader.gcmTagSize
            guard let blockBytes = try reader.read(upToCount: expectedTotalLen),
                  blockBytes.count == expectedTotalLen else {
                throw CryptoEngineError.truncatedBlock(blockIndex)
            }
            let ciphertext = blockBytes.prefix(expectedCipherLen)
            let tag = blockBytes.suffix(EncryptedChunkHeader.gcmTagSize)
            let nonce = try makeNonce(partIndex: header.partIndex, blockIndex: blockIndex)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let plaintext: Data
            do {
                plaintext = try AES.GCM.open(box, using: chunkKey)
            } catch {
                throw CryptoEngineError.authenticationFailed
            }
            try outputHandle.write(contentsOf: plaintext)
            totalDecrypted += UInt64(plaintext.count)
        }
        return totalDecrypted
    }

    /// Computes exact byte offsets inside an encrypted chunk needed to satisfy a plaintext range request.
    public static func mapPlainRangeToEncrypted(
        plainRange: Range<UInt64>,
        header: EncryptedChunkHeader
    ) throws -> EncryptedRangeMapping {
        guard !plainRange.isEmpty, plainRange.upperBound <= header.plainLength else {
            throw CryptoEngineError.invalidRange
        }
        let bs = UInt64(header.blockSize)
        let firstBlock = plainRange.lowerBound / bs
        let lastBlock = (plainRange.upperBound - 1) / bs
        let startOffset = header.encryptedOffset(forBlock: firstBlock)
        let endOffset = header.encryptedOffset(forBlock: lastBlock) + UInt64(header.encryptedBlockSize(at: lastBlock))
        let leadingTrim = Int(plainRange.lowerBound - firstBlock * bs)
        let plainLen = Int(plainRange.upperBound - plainRange.lowerBound)
        return EncryptedRangeMapping(
            firstBlockIndex: firstBlock,
            lastBlockIndex: lastBlock,
            encryptedOffset: startOffset,
            encryptedLength: endOffset - startOffset,
            leadingTrimBytes: leadingTrim,
            requestedPlainLength: plainLen
        )
    }

    /// Decrypts a contiguous slice of encrypted blocks (fetched via HTTP/TDLib offset+limit) and trims to exact plaintext range.
    public static func decryptMappedBlocks(
        encryptedBytes: Data,
        mapping: EncryptedRangeMapping,
        header: EncryptedChunkHeader,
        masterKey: SymmetricKey
    ) throws -> Data {
        let chunkKey = deriveChunkKey(masterKey: masterKey, fileSalt: header.fileSalt, partIndex: header.partIndex)
        var plainAccum = Data()
        plainAccum.reserveCapacity(mapping.requestedPlainLength + mapping.leadingTrimBytes)

        var cursor = 0
        for blockIndex in mapping.firstBlockIndex...mapping.lastBlockIndex {
            let cipherLen = header.plaintextBlockSize(at: blockIndex)
            let blockTotal = cipherLen + EncryptedChunkHeader.gcmTagSize
            guard cursor + blockTotal <= encryptedBytes.count else {
                throw CryptoEngineError.truncatedBlock(blockIndex)
            }
            let sliceStart = encryptedBytes.startIndex + cursor
            let ciphertext = encryptedBytes[sliceStart..<(sliceStart + cipherLen)]
            let tag = encryptedBytes[(sliceStart + cipherLen)..<(sliceStart + blockTotal)]
            let nonce = try makeNonce(partIndex: header.partIndex, blockIndex: blockIndex)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            do {
                let plain = try AES.GCM.open(box, using: chunkKey)
                plainAccum.append(plain)
            } catch {
                throw CryptoEngineError.authenticationFailed
            }
            cursor += blockTotal
        }

        let start = plainAccum.startIndex + mapping.leadingTrimBytes
        let end = start + mapping.requestedPlainLength
        guard end <= plainAccum.endIndex else {
            throw CryptoEngineError.invalidRange
        }
        return Data(plainAccum[start..<end])
    }

    /// Convenience helper: random-access decrypt directly from a local encrypted chunk file.
    public static func decryptPlainRange(
        _ plainRange: Range<UInt64>,
        fromEncryptedFile url: URL,
        masterKey: SymmetricKey
    ) throws -> Data {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        guard let headerData = try reader.read(upToCount: EncryptedChunkHeader.headerSize),
              headerData.count == EncryptedChunkHeader.headerSize else {
            throw CryptoEngineError.truncatedHeader
        }
        let header = try EncryptedChunkHeader.parse(headerData)
        let mapping = try mapPlainRangeToEncrypted(plainRange: plainRange, header: header)
        try reader.seek(toOffset: mapping.encryptedOffset)
        guard let encBytes = try reader.read(upToCount: Int(mapping.encryptedLength)),
              encBytes.count == Int(mapping.encryptedLength) else {
            throw CryptoEngineError.truncatedBlock(mapping.firstBlockIndex)
        }
        return try decryptMappedBlocks(
            encryptedBytes: encBytes,
            mapping: mapping,
            header: header,
            masterKey: masterKey
        )
    }
}

// MARK: - Byte & Hex Helpers

public extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt64) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }

    init?(hexString: String) {
        let clean = hexString
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-")))
            .joined()
        guard clean.count.isMultiple(of: 2), !clean.isEmpty else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let b = UInt8(clean[index..<next], radix: 16) else { return nil }
            bytes.append(b)
            index = next
        }
        self = Data(bytes)
    }
}

public extension SHA256.Digest {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

private extension Array where Element == UInt8 {
    func readBigEndianUInt32(at offset: Int) -> UInt32 {
        (UInt32(self[offset]) << 24)
            | (UInt32(self[offset + 1]) << 16)
            | (UInt32(self[offset + 2]) << 8)
            | UInt32(self[offset + 3])
    }

    func readBigEndianUInt64(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(self[offset + i])
        }
        return value
    }
}

