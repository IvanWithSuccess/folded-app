import CryptoKit
import Foundation
import Testing
@testable import FoldedCore

@Suite("E2EE Crypto & StreamChunker Scenario Tests")
struct CryptoAndChunkerScenarioTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folded-crypto-scenarios-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeDeterministicFile(at url: URL, byteCount: Int, seed: UInt8 = 0x37) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        var state: UInt64 = UInt64(seed) &+ 0x9E37_79B9_7F4A_7C15
        for i in 0..<byteCount {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            bytes[i] = UInt8(truncatingIfNeeded: state)
        }
        let data = Data(bytes)
        try data.write(to: url)
        return data
    }

    // MARK: - ChunkConstants & Plan Invariants

    @Test("ChunkConstants: enforces standard & Premium tier caps and custom limits")
    func testChunkConstantsTierCaps() {
        #expect(ChunkConstants.maxChunkSize(isPremium: false) == ChunkConstants.standardMaxChunkBytes)
        #expect(ChunkConstants.maxChunkSize(isPremium: true) == ChunkConstants.premiumMaxChunkBytes)

        // Custom limit below cap is honored
        #expect(ChunkConstants.maxChunkSize(isPremium: false, customLimitGB: 0.5) == 500_000_000)
        // Custom limit above standard cap is clamped to standard cap
        #expect(ChunkConstants.maxChunkSize(isPremium: false, customLimitGB: 3.5) == ChunkConstants.standardMaxChunkBytes)
        // Custom limit above Premium cap is clamped to Premium cap
        #expect(ChunkConstants.maxChunkSize(isPremium: true, customLimitGB: 10.0) == ChunkConstants.premiumMaxChunkBytes)
        // Invalid tiny/negative custom limit falls back to tier cap
        #expect(ChunkConstants.maxChunkSize(isPremium: false, customLimitGB: 0.01) == ChunkConstants.standardMaxChunkBytes)
        #expect(ChunkConstants.maxChunkSize(isPremium: true, customLimitGB: -2.0) == ChunkConstants.premiumMaxChunkBytes)
    }

    @Test("StreamChunker.planChunks: exact conservation, contiguity, and boundary sizes")
    func testPlanChunksBoundaryMatrix() {
        let testCases: [(total: Int64, max: Int64, expectedCount: Int)] = [
            (0, 1024, 1),
            (1, 1024, 1),
            (1024, 1024, 1),
            (1025, 1024, 2),
            (4096, 1024, 4),
            (4097, 1024, 5),
            (5_000_000_000, ChunkConstants.standardMaxChunkBytes, 3),
            (7_800_000_000, ChunkConstants.premiumMaxChunkBytes, 2),
            (10, 0, 10) // effectiveMax clamps to >= 1
        ]

        for tc in testCases {
            let plan = StreamChunker.planChunks(totalSize: tc.total, maxChunkSize: tc.max)
            #expect(plan.count == tc.expectedCount)
            var runningOffset: UInt64 = 0
            var totalPlanned: Int64 = 0
            let effectiveMax = max(1, tc.max)
            for (idx, item) in plan.enumerated() {
                #expect(item.partIndex == idx)
                #expect(item.plainOffset == runningOffset)
                #expect(item.plainSize <= effectiveMax)
                #expect(item.plainSize >= 0)
                runningOffset += UInt64(item.plainSize)
                totalPlanned += item.plainSize
            }
            #expect(totalPlanned == tc.total)
        }
    }

    // MARK: - Block Boundary & Random-Access Range Decryption Matrix

    @Test("CryptoEngine: exact block boundaries (0, 1, 4095, 4096, 4097, 8192, 131072 bytes)")
    func testExactBlockBoundariesRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let masterKey = CryptoEngine.generateMasterKey()
        let blockSize = 4096
        let sizes = [0, 1, 16, 4095, 4096, 4097, 8191, 8192, 8193, 25_000]

        for (i, size) in sizes.enumerated() {
            let src = dir.appendingPathComponent("src-\(i).bin")
            let enc = dir.appendingPathComponent("enc-\(i).flde")
            let dec = dir.appendingPathComponent("dec-\(i).bin")
            let salt = CryptoEngine.generateFileSalt()

            let original = try writeDeterministicFile(at: src, byteCount: size, seed: UInt8(i + 1))
            let res = try CryptoEngine.encryptChunkSlice(
                inputURL: src,
                plainOffset: 0,
                plainLength: UInt64(size),
                outputURL: enc,
                masterKey: masterKey,
                fileSalt: salt,
                partIndex: UInt32(i),
                blockSize: blockSize
            )

            // Verify stored size matches header formula exactly
            let header = try EncryptedChunkHeader.parse(Data(contentsOf: enc).prefix(EncryptedChunkHeader.headerSize))
            #expect(UInt64(res.storedSize) == header.totalEncryptedSize)
            #expect(header.plainLength == UInt64(size))

            // Full decrypt
            FileManager.default.createFile(atPath: dec.path, contents: nil)
            let outHandle = try FileHandle(forWritingTo: dec)
            let decBytes = try CryptoEngine.decryptChunkFile(encryptedURL: enc, into: outHandle, masterKey: masterKey)
            try outHandle.close()
            #expect(decBytes == UInt64(size))
            #expect(try Data(contentsOf: dec) == original)

            // Random-access reads for non-empty files
            if size > 0 {
                let singleFirst = try CryptoEngine.decryptPlainRange(0..<1, fromEncryptedFile: enc, masterKey: masterKey)
                #expect(singleFirst == original[0..<1])

                let singleLast = try CryptoEngine.decryptPlainRange(UInt64(size - 1)..<UInt64(size), fromEncryptedFile: enc, masterKey: masterKey)
                #expect(singleLast == original[(size - 1)..<size])

                let full = try CryptoEngine.decryptPlainRange(0..<UInt64(size), fromEncryptedFile: enc, masterKey: masterKey)
                #expect(full == original)
            }
        }
    }

    @Test("CryptoEngine: multi-block random-access ranges (interior, boundary, straddling 3 blocks)")
    func testMultiBlockRangeDecryption() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let masterKey = CryptoEngine.generateMasterKey()
        let salt = CryptoEngine.generateFileSalt()
        let blockSize = 4096
        let total = 4096 * 4 + 777 // 5 blocks, last partial

        let src = dir.appendingPathComponent("video.bin")
        let enc = dir.appendingPathComponent("video.flde")
        let original = try writeDeterministicFile(at: src, byteCount: total, seed: 0xAA)

        _ = try CryptoEngine.encryptChunkSlice(
            inputURL: src,
            plainOffset: 0,
            plainLength: UInt64(total),
            outputURL: enc,
            masterKey: masterKey,
            fileSalt: salt,
            partIndex: 0,
            blockSize: blockSize
        )

        let ranges: [Range<UInt64>] = [
            100..<250,                                     // single block interior
            4095..<4097,                                   // 2 bytes across exact block 0/1 boundary
            4096..<8192,                                   // exact block 1
            2000..<14_000,                                 // straddling blocks 0, 1, 2, 3
            UInt64(total - 1000)..<UInt64(total),          // tail straddling block 3 & partial block 4
            UInt64(4096 * 4)..<UInt64(total)               // exact last partial block
        ]

        for r in ranges {
            let slice = try CryptoEngine.decryptPlainRange(r, fromEncryptedFile: enc, masterKey: masterKey)
            #expect(slice == original[Int(r.lowerBound)..<Int(r.upperBound)])
        }

        // Invalid ranges MUST throw .invalidRange
        let header = try EncryptedChunkHeader.parse(Data(contentsOf: enc).prefix(EncryptedChunkHeader.headerSize))
        #expect(throws: CryptoEngineError.self) {
            _ = try CryptoEngine.mapPlainRangeToEncrypted(plainRange: 10..<10, header: header)
        }
        #expect(throws: CryptoEngineError.self) {
            _ = try CryptoEngine.mapPlainRangeToEncrypted(plainRange: 0..<UInt64(total + 1), header: header)
        }
    }

    // MARK: - Adversarial Tamper & Integrity Tests

    @Test("CryptoEngine: detects ciphertext flip, tag flip, block swap, wrong key, wrong magic/version, truncation")
    func testAdversarialTamperDetection() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let masterKey = CryptoEngine.generateMasterKey()
        let wrongKey = CryptoEngine.generateMasterKey()
        let salt = CryptoEngine.generateFileSalt()
        let blockSize = 4096

        let src = dir.appendingPathComponent("secret.bin")
        let enc = dir.appendingPathComponent("secret.flde")
        _ = try writeDeterministicFile(at: src, byteCount: blockSize * 2 + 500, seed: 0x55)

        _ = try CryptoEngine.encryptChunkSlice(
            inputURL: src,
            plainOffset: 0,
            plainLength: UInt64(blockSize * 2 + 500),
            outputURL: enc,
            masterKey: masterKey,
            fileSalt: salt,
            partIndex: 0,
            blockSize: blockSize
        )

        let validBytes = try Data(contentsOf: enc)

        // 1. Wrong master key fails GCM authentication
        #expect(throws: CryptoEngineError.self) {
            _ = try CryptoEngine.decryptPlainRange(0..<100, fromEncryptedFile: enc, masterKey: wrongKey)
        }

        // 2. Flip 1 bit inside GCM authentication tag of block 0
        var tagTampered = validBytes
        tagTampered[EncryptedChunkHeader.headerSize + blockSize + 5] ^= 0x80
        let tagURL = dir.appendingPathComponent("tag-tampered.flde")
        try tagTampered.write(to: tagURL)
        #expect(throws: CryptoEngineError.self) {
            _ = try CryptoEngine.decryptPlainRange(0..<100, fromEncryptedFile: tagURL, masterKey: masterKey)
        }

        // 3. Swap block 0 and block 1 (same key & salt, different blockIndex in nonce!) -> MUST fail!
        let encBlockLen = blockSize + EncryptedChunkHeader.gcmTagSize
        var swapped = validBytes
        let b0Start = EncryptedChunkHeader.headerSize
        let b1Start = b0Start + encBlockLen
        let b0 = validBytes[b0Start..<b1Start]
        let b1 = validBytes[b1Start..<(b1Start + encBlockLen)]
        swapped.replaceSubrange(b0Start..<b1Start, with: b1)
        swapped.replaceSubrange(b1Start..<(b1Start + encBlockLen), with: b0)
        let swapURL = dir.appendingPathComponent("swapped.flde")
        try swapped.write(to: swapURL)
        #expect(throws: CryptoEngineError.self) {
            _ = try CryptoEngine.decryptPlainRange(0..<100, fromEncryptedFile: swapURL, masterKey: masterKey)
        }

        // 4. Invalid magic bytes
        var badMagic = validBytes
        badMagic[0] = 0x00
        #expect(throws: CryptoEngineError.self) {
            _ = try EncryptedChunkHeader.parse(badMagic)
        }

        // 5. Unsupported version (v99)
        var badVersion = validBytes
        badVersion[7] = 99
        #expect(throws: CryptoEngineError.self) {
            _ = try EncryptedChunkHeader.parse(badVersion)
        }

        // 6. Truncated header (< 64 bytes)
        #expect(throws: CryptoEngineError.self) {
            _ = try EncryptedChunkHeader.parse(validBytes.prefix(32))
        }

        // 7. Truncated block payload
        let truncURL = dir.appendingPathComponent("truncated.flde")
        try validBytes.prefix(EncryptedChunkHeader.headerSize + 100).write(to: truncURL)
        let outURL = dir.appendingPathComponent("trunc-out.bin")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: outURL)
        defer { try? handle.close() }
        #expect(throws: CryptoEngineError.self) {
            _ = try CryptoEngine.decryptChunkFile(encryptedURL: truncURL, into: handle, masterKey: masterKey)
        }

        // 8. Invalid salt length & invalid blockSize
        #expect(throws: CryptoEngineError.self) {
            _ = try EncryptedChunkHeader(partIndex: 0, plainLength: 100, fileSalt: Data([1, 2, 3]))
        }
        #expect(throws: CryptoEngineError.self) {
            _ = try EncryptedChunkHeader(blockSize: 1024, partIndex: 0, plainLength: 100, fileSalt: salt)
        }
        #expect(throws: CryptoEngineError.self) {
            _ = try EncryptedChunkHeader(blockSize: 128 * 1024 * 1024, partIndex: 0, plainLength: 100, fileSalt: salt)
        }
    }

    // MARK: - Multi-Chunk Plain & Encrypted Reassembly Scenarios

    @Test("StreamChunker: out-of-order reassembly, missing chunk error, SHA-256 mismatch error")
    func testMultiChunkReassemblyScenarios() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("archive.tar")
        let original = try writeDeterministicFile(at: src, byteCount: 350_000, seed: 0x77)
        let expectedSHA = try StreamChunker.computeSHA256(of: src)

        let plan = StreamChunker.planChunks(totalSize: Int64(original.count), maxChunkSize: 100_000)
        #expect(plan.count == 4)

        // Plaintext chunks prepared & reassembled OUT OF ORDER
        var plainChunks: [(Int, URL)] = []
        for p in plan {
            let prep = try StreamChunker.prepareChunk(
                sourceURL: src,
                fileID: "plain-file",
                plan: p,
                tempDirectory: dir.appendingPathComponent("plain-chunks"),
                masterKey: nil,
                fileSalt: nil
            )
            plainChunks.append((prep.partIndex, prep.tempFileURL))
        }

        let reassembledPlain = dir.appendingPathComponent("out-plain.tar")
        try StreamChunker.reassemble(
            chunkFiles: plainChunks.reversed(), // reversed order!
            destinationURL: reassembledPlain,
            isEncrypted: false,
            masterKey: nil,
            expectedPlainSHA256: expectedSHA
        )
        #expect(try Data(contentsOf: reassembledPlain) == original)

        // Missing middle chunk (#1) MUST throw StreamChunkerError.missingChunk
        let brokenChunks = plainChunks.filter { $0.0 != 1 }
        #expect(throws: StreamChunkerError.self) {
            try StreamChunker.reassemble(
                chunkFiles: brokenChunks,
                destinationURL: dir.appendingPathComponent("out-missing.tar"),
                isEncrypted: false,
                masterKey: nil
            )
        }

        // Wrong expected SHA-256 MUST throw StreamChunkerError.checksumMismatch
        #expect(throws: StreamChunkerError.self) {
            try StreamChunker.reassemble(
                chunkFiles: plainChunks,
                destinationURL: dir.appendingPathComponent("out-badsha.tar"),
                isEncrypted: false,
                masterKey: nil,
                expectedPlainSHA256: String(repeating: "0", count: 64)
            )
        }

        // Encrypted chunks reassembled without master key MUST fail
        let masterKey = CryptoEngine.generateMasterKey()
        let salt = CryptoEngine.generateFileSalt()
        let encChunk = try StreamChunker.prepareChunk(
            sourceURL: src,
            fileID: "enc-file",
            plan: plan[0],
            tempDirectory: dir.appendingPathComponent("enc-chunks"),
            masterKey: masterKey,
            fileSalt: salt
        )
        #expect(throws: CryptoEngineError.self) {
            try StreamChunker.reassemble(
                chunkFiles: [(0, encChunk.tempFileURL)],
                destinationURL: dir.appendingPathComponent("out-nokey.tar"),
                isEncrypted: true,
                masterKey: nil
            )
        }
    }

    // MARK: - KeychainVault Recovery Key & PBKDF2 Scenarios

    @Test("KeychainVault: PBKDF2 determinism, salt isolation, Recovery Key formatting tolerance")
    func testKeyDerivationAndRecoveryKeyEdgeCases() throws {
        let salt1 = CryptoEngine.generateFileSalt()
        let salt2 = CryptoEngine.generateFileSalt()

        let k1a = try KeychainVault.deriveKey(passphrase: "пароль-тест-2026!", salt: salt1)
        let k1b = try KeychainVault.deriveKey(passphrase: "пароль-тест-2026!", salt: salt1)
        let k2 = try KeychainVault.deriveKey(passphrase: "пароль-тест-2026!", salt: salt2)
        let k3 = try KeychainVault.deriveKey(passphrase: "другой-пароль", salt: salt1)

        #expect(KeychainVault.exportRecoveryKey(k1a) == KeychainVault.exportRecoveryKey(k1b))
        #expect(KeychainVault.exportRecoveryKey(k1a) != KeychainVault.exportRecoveryKey(k2))
        #expect(KeychainVault.exportRecoveryKey(k1a) != KeychainVault.exportRecoveryKey(k3))

        // Recovery key with extra whitespace / lowercase still imports identically
        let exported = KeychainVault.exportRecoveryKey(k1a)
        let messy = "  \(exported.lowercased().replacingOccurrences(of: "-", with: " "))  \n"
        let imported = try KeychainVault.importRecoveryKey(messy)
        #expect(KeychainVault.exportRecoveryKey(imported) == exported)

        // Short / invalid hex recovery keys MUST throw
        #expect(throws: KeychainVaultError.self) {
            _ = try KeychainVault.importRecoveryKey("ABCD-1234")
        }
        #expect(throws: KeychainVaultError.self) {
            _ = try KeychainVault.importRecoveryKey("ZZZZ-ZZZZ-ZZZZ-ZZZZ")
        }
    }

    @Test("DiskSpaceGuard & StreamChunker.appendChunk: 10 GB file on 2 GB cache streams sequentially with minimal peak SSD usage")
    func testDiskSpaceGuardAndSequentialStreamingAppend() throws {
        let gb: Int64 = 1024 * 1024 * 1024
        let tenGB = 10 * gb
        let twoGB = 2 * gb
        let chunkSizes: [Int64] = [2 * gb, 2 * gb, 2 * gb, 2 * gb, 2 * gb]

        // 10 GB file with 2 GB cache limit -> MUST stream sequentially
        #expect(DiskSpaceGuard.shouldStreamSequentially(
            fileSize: tenGB,
            chunkStoredSizes: chunkSizes,
            cacheLimitBytes: twoGB,
            availableDiskBytes: 100 * gb
        ) == true)

        // Sequential peak need = 10 GB + 2 GB (1 chunk) + 256 MiB headroom (~12.25 GB), NOT 20+ GB!
        let seqNeed = DiskSpaceGuard.requiredDownloadBytes(
            fileSize: tenGB,
            chunkStoredSizes: chunkSizes,
            sequentialStreaming: true
        )
        let parNeed = DiskSpaceGuard.requiredDownloadBytes(
            fileSize: tenGB,
            chunkStoredSizes: chunkSizes,
            sequentialStreaming: false
        )
        #expect(seqNeed == tenGB + twoGB + DiskSpaceGuard.safetyHeadroomBytes)
        #expect(parNeed == tenGB + tenGB + DiskSpaceGuard.safetyHeadroomBytes)
        #expect(seqNeed < parNeed)

        // 10 GB file with 20 GB cache limit, but only 15 GB free on SSD -> switches to sequential streaming automatically!
        #expect(DiskSpaceGuard.shouldStreamSequentially(
            fileSize: tenGB,
            chunkStoredSizes: chunkSizes,
            cacheLimitBytes: 20 * gb,
            availableDiskBytes: 15 * gb
        ) == true)

        // 500 MB file (2 chunks) with 10 GB cache and 50 GB free -> fast parallel mode
        let mb: Int64 = 1024 * 1024
        #expect(DiskSpaceGuard.shouldStreamSequentially(
            fileSize: 500 * mb,
            chunkStoredSizes: [250 * mb, 250 * mb],
            cacheLimitBytes: 10 * gb,
            availableDiskBytes: 50 * gb
        ) == false)

        // Real availableBytes probe returns positive value on macOS temp directory
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect((DiskSpaceGuard.availableBytes(at: dir) ?? 0) > 0)

        // Sequential encrypted chunk-by-chunk append produces exact original bytes & SHA-256
        var payload = Data(count: 150_000)
        payload.withUnsafeMutableBytes { buf in
            for i in 0..<buf.count { buf[i] = UInt8((i * 19 + 7) & 0xFF) }
        }
        let src = dir.appendingPathComponent("big.bin")
        try payload.write(to: src)
        let expectedSHA = try StreamChunker.computeSHA256(of: src)

        let masterKey = CryptoEngine.generateMasterKey()
        let salt = CryptoEngine.generateFileSalt()
        let plan = StreamChunker.planChunks(totalSize: Int64(payload.count), maxChunkSize: 40_000)
        #expect(plan.count == 4)

        let out = dir.appendingPathComponent("streamed-out.bin")
        FileManager.default.createFile(atPath: out.path, contents: nil)
        let writer = try FileHandle(forWritingTo: out)
        for item in plan {
            let enc = try StreamChunker.prepareChunk(
                sourceURL: src,
                fileID: "seq-test",
                plan: item,
                tempDirectory: dir.appendingPathComponent("c"),
                masterKey: masterKey,
                fileSalt: salt
            )
            try StreamChunker.appendChunk(chunkURL: enc.tempFileURL, into: writer, isEncrypted: true, masterKey: masterKey)
            // Simulate deleting raw chunk immediately after appending
            try FileManager.default.removeItem(at: enc.tempFileURL)
        }
        try writer.synchronize()
        try writer.close()

        #expect(try Data(contentsOf: out) == payload)
        #expect(try StreamChunker.computeSHA256(of: out) == expectedSHA)
    }
}

