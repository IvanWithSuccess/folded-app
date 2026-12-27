import CryptoKit
import FoldedCore
import Foundation
import Testing

@Suite("Adversarial, Security & Unhappy-Path Scenario Tests")
struct AdversarialAndSecurityScenarioTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folded-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. Path Traversal, Null-Byte & Filename Abuse

    @Test("SafePathValidator: neutralizes traversal, NUL bytes, HFS colons, dot-only, and overlong UTF-8 names")
    func testFilenameSanitizationAdversarial() {
        #expect(SafePathValidator.sanitizeFileName(".", fallback: "File") == "File")
        #expect(SafePathValidator.sanitizeFileName("..", fallback: "Folder") == "Folder")
        #expect(SafePathValidator.sanitizeFileName("...", fallback: "File") == "File")
        #expect(SafePathValidator.sanitizeFileName("   \n\t  ", fallback: "File") == "File")
        #expect(SafePathValidator.sanitizeFileName("foo/bar\\baz:qux.txt") == "foo_bar_baz_qux.txt")
        #expect(SafePathValidator.sanitizeFileName("evil\u{0000}.pdf") == "evil.pdf")
        #expect(SafePathValidator.sanitizeFileName("ctrl\u{0007}\u{001B}\u{007F}name.png") == "ctrlname.png")

        // 400-byte emoji + Cyrillic name must truncate safely <= 240 UTF-8 bytes while preserving extension
        let hugeName = String(repeating: "файл🚀", count: 50) + ".docx"
        let truncated = SafePathValidator.sanitizeFileName(hugeName)
        #expect(truncated.utf8.count <= SafePathValidator.maxFileNameUTF8Bytes)
        #expect(truncated.hasSuffix(".docx"))

        // Malicious file IDs injected via manifest MUST NOT escape cache/thumbnail directories
        let safeNormal = SafePathValidator.safeIdentifierComponent("abc-123_XYZ")
        #expect(safeNormal == "abc-123_XYZ")

        let evilID = "../../../../etc/passwd"
        let neutralized = SafePathValidator.safeIdentifierComponent(evilID)
        #expect(!neutralized.contains("/"))
        #expect(!neutralized.contains(".."))
        #expect(neutralized.hasPrefix("id-"))
        // Deterministic mapping
        #expect(SafePathValidator.safeIdentifierComponent(evilID) == neutralized)
    }

    @Test("SafePathValidator.safeChildURL: blocks .., absolute paths, NUL bytes, and planted symlinks")
    func testSafeChildURLBlocksEscapesAndSymlinks() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("mirror", isDirectory: true)
        let outside = dir.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        // Happy path: valid nested path (including spaces & Unicode)
        let valid = SafePathValidator.safeChildURL(root: root, relativePath: "Проекты/2026/отчёт.pdf")
        #expect(valid != nil)

        // Unhappy paths: every classic path-traversal payload MUST be rejected
        let attacks = [
            "",
            ".",
            "..",
            "../outside/pwned.txt",
            "sub/../../outside/pwned.txt",
            "/etc/passwd",
            "sub//double-slash.txt",
            "back\\slash.txt",
            "null\u{0000}byte.txt",
            "newline\nattack.txt",
            "sub/./file.txt"
        ]
        for payload in attacks {
            #expect(SafePathValidator.safeChildURL(root: root, relativePath: payload) == nil, "Must reject payload: \(payload)")
        }

        // Planted directory symlink inside mirror pointing outside -> MUST be rejected!
        let symlinkDir = root.appendingPathComponent("linkdir")
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: outside)
        #expect(SafePathValidator.safeChildURL(root: root, relativePath: "linkdir/secret.txt") == nil)

        // Planted file symlink at destination -> MUST be rejected!
        let outsideFile = outside.appendingPathComponent("target.txt")
        try Data("do-not-overwrite".utf8).write(to: outsideFile)
        let symlinkFile = root.appendingPathComponent("target.txt")
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: outsideFile)
        #expect(SafePathValidator.safeChildURL(root: root, relativePath: "target.txt") == nil)
        #expect(SafePathValidator.isSymbolicLink(atPath: symlinkFile.path) == true)
    }

    @Test("SafePathValidator.isPathInside: confines IPC file paths strictly inside tempDirectory")
    func testIPCPathConfinement() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let tmpDir = dir.appendingPathComponent("tmp", isDirectory: true)
        let secretDir = dir.appendingPathComponent("secret", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)

        let secretFile = secretDir.appendingPathComponent("id_rsa")
        try Data("PRIVATE KEY".utf8).write(to: secretFile)

        // Legitimate staged file inside tmpDir
        let validDest = tmpDir.appendingPathComponent("fp-123-report.pdf").path
        #expect(SafePathValidator.isPathInside(directory: tmpDir, candidatePath: validDest) == true)

        // Direct external file & traversal attempts -> REJECTED
        #expect(SafePathValidator.isPathInside(directory: tmpDir, candidatePath: secretFile.path) == false)
        #expect(SafePathValidator.isPathInside(directory: tmpDir, candidatePath: "/etc/passwd") == false)
        #expect(SafePathValidator.isPathInside(directory: tmpDir, candidatePath: tmpDir.path + "/../secret/id_rsa") == false)
        #expect(SafePathValidator.isPathInside(directory: tmpDir, candidatePath: tmpDir.path + "/evil\u{0000}.txt") == false)

        // Symlink inside tmpDir pointing to secretFile -> REJECTED
        let sym = tmpDir.appendingPathComponent("staged-link.dat")
        try FileManager.default.createSymbolicLink(at: sym, withDestinationURL: secretFile)
        #expect(SafePathValidator.isPathInside(directory: tmpDir, candidatePath: sym.path) == false)
    }

    // MARK: - 2. Mirror Root Abuse & Infinite Feedback Loop Prevention

    @Test("MirrorPathGuard: rejects /, /System, ~, ~/Library/CloudStorage, AppGroup, symlinks, and overlapping mirrors")
    func testMirrorPathGuardBlocksDangerousRoots() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fakeHome = dir.appendingPathComponent("Users/testuser", isDirectory: true)
        let fakeAppRoot = fakeHome.appendingPathComponent("Library/Group Containers/TEAM.com.folded.cloud", isDirectory: true)
        let fakeCloudStorage = fakeHome.appendingPathComponent("Library/CloudStorage/FoldedCloud", isDirectory: true)
        let docsA = fakeHome.appendingPathComponent("Documents/WorkA", isDirectory: true)
        let docsASub = docsA.appendingPathComponent("Subfolder", isDirectory: true)
        let docsB = fakeHome.appendingPathComponent("Documents/WorkB", isDirectory: true)
        let symlinkMirror = fakeHome.appendingPathComponent("Documents/SymlinkFolder")

        for u in [fakeHome, fakeAppRoot, fakeCloudStorage, docsA, docsASub, docsB] {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: symlinkMirror, withDestinationURL: docsB)

        // Protected system & root locations
        for bad in ["/", "/System", "/System/Library", "/Library", "/Applications", "/private/etc", fakeHome.path, fakeHome.appendingPathComponent("Library").path] {
            let err = MirrorPathGuard.validateMirrorLocalURL(
                URL(fileURLWithPath: bad),
                appRootDirectory: fakeAppRoot,
                homeDirectory: fakeHome
            )
            #expect(err != nil, "Must block protected location: \(bad)")
        }

        // CloudStorage (Folded Cloud / iCloud / Google Drive) -> infinite sync loop!
        #expect(
            MirrorPathGuard.validateMirrorLocalURL(
                fakeCloudStorage,
                appRootDirectory: fakeAppRoot,
                homeDirectory: fakeHome
            ) == .overlapsCloudStorage
        )

        // App internal data (TDLib / SQLite / cache) -> exfiltration + infinite loop!
        #expect(
            MirrorPathGuard.validateMirrorLocalURL(
                fakeAppRoot.appendingPathComponent("tdlib"),
                appRootDirectory: fakeAppRoot,
                homeDirectory: fakeHome
            ) == .overlapsAppInternalData
        )

        // Symlink as mirror root -> rejected!
        #expect(
            MirrorPathGuard.validateMirrorLocalURL(
                symlinkMirror,
                appRootDirectory: fakeAppRoot,
                homeDirectory: fakeHome
            ) == .symbolicLinkNotAllowed
        )

        // Happy path: clean working folder accepted
        #expect(
            MirrorPathGuard.validateMirrorLocalURL(
                docsA,
                appRootDirectory: fakeAppRoot,
                homeDirectory: fakeHome,
                existingMirrorPaths: []
            ) == nil
        )

        // Overlapping existing mirror (same, child, parent) -> rejected!
        #expect(
            MirrorPathGuard.validateMirrorLocalURL(
                docsA,
                appRootDirectory: fakeAppRoot,
                homeDirectory: fakeHome,
                existingMirrorPaths: [docsA.path]
            ) != nil
        )
        #expect(
            MirrorPathGuard.validateMirrorLocalURL(
                docsASub,
                appRootDirectory: fakeAppRoot,
                homeDirectory: fakeHome,
                existingMirrorPaths: [docsA.path]
            ) != nil
        )
        #expect(
            MirrorPathGuard.validateMirrorLocalURL(
                fakeHome.appendingPathComponent("Documents"),
                appRootDirectory: fakeAppRoot,
                homeDirectory: fakeHome,
                existingMirrorPaths: [docsA.path]
            ) != nil
        )

        // Independent sibling folder -> accepted!
        #expect(
            MirrorPathGuard.validateMirrorLocalURL(
                docsB,
                appRootDirectory: fakeAppRoot,
                homeDirectory: fakeHome,
                existingMirrorPaths: [docsA.path]
            ) == nil
        )
    }

    // MARK: - 3. Zlib Zip-Bomb DoS & Malformed Manifest Abuse

    @Test("ManifestCodec: rejects zlib decompression bomb, oversized JSON, UInt64 overflow, and corrupt inputs")
    func testManifestCodecZipBombAndMalformedInputs() throws {
        // Construct a real zlib zip-bomb: 4 MiB of zeros compresses to ~4 KB
        let fourMiB = Data(repeating: 0x00, count: 4 * 1024 * 1024)
        let tinyBomb = try (fourMiB as NSData).compressed(using: .zlib) as Data
        #expect(tinyBomb.count < 20_000)

        // Decoding with 256 KiB cap MUST abort immediately with manifestTooLarge (no OOM)
        #expect(throws: ManifestCodecError.manifestTooLarge(limitBytes: 256 * 1024)) {
            _ = try ManifestCodec.decodeAny(
                tinyBomb,
                savedMessagesChatID: 1,
                maxDecompressedBytes: 256 * 1024
            )
        }

        // Oversized plain JSON MUST also be rejected
        let hugeJSON = Data(("{\"version\":2,\"pad\":\"" + String(repeating: "a", count: 300_000) + "\"}").utf8)
        #expect(throws: ManifestCodecError.manifestTooLarge(limitBytes: 256 * 1024)) {
            _ = try ManifestCodec.decodeAny(
                hugeJSON,
                savedMessagesChatID: 1,
                maxDecompressedBytes: 256 * 1024
            )
        }

        // Random garbage bytes MUST throw cleanly (not crash)
        let garbage = CryptoEngine.generateRandomBytes(count: 1024)
        #expect(throws: Error.self) {
            _ = try ManifestCodec.decodeAny(garbage, savedMessagesChatID: 1)
        }

        // v1 manifest with UInt64.max (would trap Int64(u64) without clamping!) -> safely clamped, zero crash
        let overflowV1 = """
        {
          "version": 1,
          "updated_at": 1700000000,
          "folders": [],
          "files": [{
            "id": "ovf-1",
            "name": "huge.bin",
            "total_size": 18446744073709551615,
            "chunk_size": 18446744073709551615,
            "chunks": [{ "chunk_id": "c1", "part_index": 0, "message_id": 10, "size_bytes": 18446744073709551615 }],
            "created_at": 1700000000
          }]
        }
        """
        let migrated = try ManifestCodec.decodeAny(Data(overflowV1.utf8), savedMessagesChatID: 123)
        #expect(migrated.wasMigratedFromV1 == true)
        #expect(migrated.manifest.files.first?.size == Int64.max)
    }

    // MARK: - 4. Cryptographic Header-Truncation, Trailing-Garbage & Weak-KDF Attacks

    @Test("CryptoEngine & KeychainVault: blocks header plainLength truncation, trailing garbage, and weak KDF params")
    func testCryptoHeaderTruncationAndWeakKDF() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = CryptoEngine.generateMasterKey()
        let salt = CryptoEngine.generateFileSalt()
        let plainURL = dir.appendingPathComponent("two-blocks.bin")
        let encURL = dir.appendingPathComponent("two-blocks.flde")
        let outURL = dir.appendingPathComponent("out.bin")

        // 2 exact blocks of 4096 bytes = 8192 bytes
        try Data(repeating: 0x5A, count: 8192).write(to: plainURL)
        _ = try CryptoEngine.encryptChunkSlice(
            inputURL: plainURL,
            plainOffset: 0,
            plainLength: 8192,
            outputURL: encURL,
            masterKey: key,
            fileSalt: salt,
            partIndex: 0,
            blockSize: 4096
        )

        // Attack 1: Append 1 trailing unauthenticated byte -> MUST fail!
        let paddedURL = dir.appendingPathComponent("padded.flde")
        var padded = try Data(contentsOf: encURL)
        padded.append(0xFF)
        try padded.write(to: paddedURL)
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let h1 = try FileHandle(forWritingTo: outURL)
        defer { try? h1.close() }
        #expect(throws: Error.self) {
            _ = try CryptoEngine.decryptChunkFile(encryptedURL: paddedURL, into: h1, masterKey: key)
        }

        // Attack 2: Tamper header plainLength from 8192 -> 4096 WITHOUT removing block 1 (size mismatch) -> MUST fail!
        let tamperedHeaderURL = dir.appendingPathComponent("tampered-len.flde")
        var tampered = try Data(contentsOf: encURL)
        // plainLength is big-endian UInt64 at bytes [16..<24]
        var halfLen = UInt64(4096).bigEndian
        withUnsafeBytes(of: &halfLen) { buf in
            tampered.replaceSubrange(16..<24, with: buf)
        }
        try tampered.write(to: tamperedHeaderURL)
        let outURL2 = dir.appendingPathComponent("out2.bin")
        FileManager.default.createFile(atPath: outURL2.path, contents: nil)
        let h2 = try FileHandle(forWritingTo: outURL2)
        defer { try? h2.close() }
        #expect(throws: Error.self) {
            _ = try CryptoEngine.decryptChunkFile(encryptedURL: tamperedHeaderURL, into: h2, masterKey: key)
        }

        // Weak PBKDF2 parameters MUST be rejected
        #expect(throws: KeychainVaultError.self) {
            _ = try KeychainVault.deriveKey(passphrase: "", salt: salt)
        }
        #expect(throws: KeychainVaultError.self) {
            _ = try KeychainVault.deriveKey(passphrase: "strong-passphrase", salt: Data([1, 2, 3]))
        }
        #expect(throws: KeychainVaultError.self) {
            _ = try KeychainVault.deriveKey(passphrase: "strong-passphrase", salt: salt, rounds: 1000)
        }

        // Tampered / malformed Recovery Keys MUST be rejected
        for badKey in ["", "ZZZZ-ZZZZ", String(repeating: "A", count: 63), String(repeating: "A", count: 65)] {
            #expect(throws: KeychainVaultError.self) {
                _ = try KeychainVault.importRecoveryKey(badKey)
            }
        }
    }

    // MARK: - 5. Numeric Edge Cases, StorageHubPolicy Bypass, FTS5 Injection & Directory Permissions

    @Test("ChunkConstants, StorageHubPolicy, FTS5 Search & AppPaths: resist NaN/Inf, unknown memberCount=0, SQLi, and open perms")
    func testNumericPolicyFTS5AndPermissionsAdversarial() throws {
        // NaN / Infinity / negative chunk limits MUST NOT trap
        #expect(ChunkConstants.maxChunkSize(isPremium: false, customLimitGB: .nan) == ChunkConstants.standardMaxChunkBytes)
        #expect(ChunkConstants.maxChunkSize(isPremium: false, customLimitGB: .infinity) == ChunkConstants.standardMaxChunkBytes)
        #expect(ChunkConstants.maxChunkSize(isPremium: true, customLimitGB: -.infinity) == ChunkConstants.premiumMaxChunkBytes)
        #expect(ChunkConstants.maxChunkSize(isPremium: false, customLimitGB: -5.0) == ChunkConstants.standardMaxChunkBytes)
        #expect(ChunkConstants.maxChunkSize(isPremium: false, customLimitGB: 1e12) == ChunkConstants.standardMaxChunkBytes)

        // Negative totalSize MUST NOT loop or crash
        let negPlan = StreamChunker.planChunks(totalSize: -500, maxChunkSize: 1024)
        #expect(negPlan.count == 1)
        #expect(negPlan[0].plainSize == 0)

        // StorageHubPolicy: unknown memberCount == 0 or negative MUST be strictly REJECTED!
        let unknownCount = StorageChannelCandidate(
            id: -1009, title: "Unloaded Channel", isChannel: true,
            isCreatorAndMember: true, hasPublicUsername: false, hasLinkedChat: false, memberCount: 0
        )
        #expect(StorageHubPolicy.isEligiblePrivateSoloChannel(unknownCount) == false)

        let supergroupNotChannel = StorageChannelCandidate(
            id: -1010, title: "Group", isChannel: false,
            isCreatorAndMember: true, hasPublicUsername: false, hasLinkedChat: false, memberCount: 1
        )
        #expect(StorageHubPolicy.isEligiblePrivateSoloChannel(supergroupNotChannel) == false)

        // FTS5 injection / malformed query strings MUST NEVER throw or corrupt SQLite
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppPaths(rootDirectory: dir.appendingPathComponent("appgroup", isDirectory: true))
        // Plant legacy fc.sock and verify ensureDirectoriesExist cleans it & sets 0o700 permissions
        try FileManager.default.createDirectory(at: paths.rootDirectory, withIntermediateDirectories: true)
        let staleSock = paths.rootDirectory.appendingPathComponent("fc.sock")
        FileManager.default.createFile(atPath: staleSock.path, contents: Data())
        try paths.ensureDirectoriesExist()
        #expect(FileManager.default.fileExists(atPath: staleSock.path) == false)
        let attrs = try FileManager.default.attributesOfItem(atPath: paths.cacheDirectory.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect(perms == 0o700)

        // Ad-hoc bare bundle IDs must NOT be treated as shareable Team-prefixed App Groups
        #expect(AppPaths.hasValidAppGroupIdentifier("com.folded.cloud") == false)
        #expect(AppPaths.hasValidAppGroupIdentifier("") == false)
        #expect(AppPaths.hasValidAppGroupIdentifier("$(TeamIdentifierPrefix)com.folded.cloud") == false)
        #expect(AppPaths.hasValidAppGroupIdentifier("ABCDE12345.com.folded.cloud") == true)
        #expect(AppPaths.hasValidAppGroupIdentifier("group.com.folded.cloud") == true)
        #expect(AppPaths.realHomeDirectoryURL().path.hasPrefix("/"))

        let db = try DatabaseManager(url: paths.databaseURL)
        _ = try db.saveFile(FileRecord(id: "f1", name: "Budget 2026.pdf", size: 100, chunkSize: 1000, storageChatID: 1), chunks: [])

        let hostileQueries = [
            "\"; DROP TABLE files; --",
            "NEAR/0 \"unclosed quote",
            "***:::^^^((()))",
            "NOT OR AND -",
            "Budget\u{0000}2026",
            "   ",
            "'"
        ]
        for q in hostileQueries {
            _ = try db.search(query: q)
        }
        // DB table still intact and happy search still works!
        #expect(try db.fetchFile(id: "f1") != nil)
        #expect(try db.search(query: "Budget").count == 1)
    }

    // MARK: - 6. Auto-Updater SemVer, Trusted GitHub Origins & SHA256SUMS Security

    @Test("ReleaseUpdatePolicy: SemVer ordering, trusted HTTPS origins, SHA256SUMS parsing, and hostile URL rejection")
    func testReleaseUpdatePolicyAndSecurity() throws {
        // SemVer parsing & ordering
        let v200 = try #require(SemanticVersion("2.0.0"))
        let v201 = try #require(SemanticVersion("v2.0.1"))
        let v210Beta = try #require(SemanticVersion("v2.1.0-beta.1"))
        let v210 = try #require(SemanticVersion("2.1.0+build.42"))
        #expect(v200 < v201)
        #expect(v201 < v210Beta)
        #expect(v210Beta < v210)
        #expect(SemanticVersion("not-a-version") == nil)
        #expect(SemanticVersion("") == nil)

        // Happy path: newer stable GitHub Release with .zip + .dmg + SHA256SUMS.txt
        let goodRelease = GitHubReleasePayload(
            tagName: "v2.1.0",
            name: "Folded Cloud v2.1.0",
            body: "Faster sync & auto-updates",
            htmlURL: "https://github.com/IvanWithSuccess/folded-app/releases/tag/v2.1.0",
            draft: false,
            prerelease: false,
            assets: [
                GitHubReleaseAsset(name: "FoldedCloud-2.1.0-macos-arm64.dmg", size: 25_000_000, browserDownloadURL: "https://github.com/IvanWithSuccess/folded-app/releases/download/v2.1.0/FoldedCloud-2.1.0-macos-arm64.dmg"),
                GitHubReleaseAsset(name: "FoldedCloud-2.1.0-macos-arm64.zip", size: 24_000_000, browserDownloadURL: "https://github.com/IvanWithSuccess/folded-app/releases/download/v2.1.0/FoldedCloud-2.1.0-macos-arm64.zip"),
                GitHubReleaseAsset(name: "SHA256SUMS.txt", size: 256, browserDownloadURL: "https://github.com/IvanWithSuccess/folded-app/releases/download/v2.1.0/SHA256SUMS.txt")
            ]
        )
        let avail = try #require(ReleaseUpdatePolicy.evaluateUpdate(release: goodRelease, currentVersion: v200))
        #expect(avail.version == SemanticVersion(major: 2, minor: 1, patch: 0))
        #expect(avail.canAutoInstall == true)

        // Same or older version -> nil
        #expect(ReleaseUpdatePolicy.evaluateUpdate(release: goodRelease, currentVersion: v210) == nil)
        // Skipped version -> nil
        #expect(ReleaseUpdatePolicy.evaluateUpdate(release: goodRelease, currentVersion: v200, skippedVersion: "2.1.0") == nil)

        // Draft / Pre-release -> nil
        let betaRelease = GitHubReleasePayload(
            tagName: "v2.2.0-beta.1",
            htmlURL: "https://github.com/IvanWithSuccess/folded-app/releases/tag/v2.2.0-beta.1",
            prerelease: true
        )
        #expect(ReleaseUpdatePolicy.evaluateUpdate(release: betaRelease, currentVersion: v200) == nil)

        // Adversarial: HTTP downgrade or untrusted host download URLs MUST be stripped/rejected!
        let hostileRelease = GitHubReleasePayload(
            tagName: "v9.9.9",
            htmlURL: "https://github.com/IvanWithSuccess/folded-app/releases/tag/v9.9.9",
            assets: [
                GitHubReleaseAsset(name: "FoldedCloud-9.9.9.zip", size: 100, browserDownloadURL: "https://evil.example.com/malware.zip"),
                GitHubReleaseAsset(name: "SHA256SUMS.txt", size: 100, browserDownloadURL: "http://github.com/IvanWithSuccess/folded-app/releases/download/v9.9.9/SHA256SUMS.txt")
            ]
        )
        let evaluatedHostile = try #require(ReleaseUpdatePolicy.evaluateUpdate(release: hostileRelease, currentVersion: v200))
        #expect(evaluatedHostile.zipAsset == nil)
        #expect(evaluatedHostile.checksumsAsset == nil)
        #expect(evaluatedHostile.canAutoInstall == false)

        // SHA256SUMS.txt parsing (standard, binary '*', subdir prefix, malformed lines ignored)
        let validHex = String(repeating: "a1b2c3d4", count: 8)
        let sumsText = """
        # comment line
        \(validHex)  dist/FoldedCloud-2.1.0-macos-arm64.zip
        \(validHex.uppercased()) *FoldedCloud-2.1.0-macos-arm64.dmg
        not-a-valid-hash  evil.zip
        1234  too-short.zip
        """
        let parsed = ReleaseUpdatePolicy.parseSHA256Sums(sumsText)
        #expect(parsed["FoldedCloud-2.1.0-macos-arm64.zip"] == validHex)
        #expect(parsed["FoldedCloud-2.1.0-macos-arm64.dmg"] == validHex)
        #expect(parsed["evil.zip"] == nil)
        #expect(parsed["too-short.zip"] == nil)
    }
}

