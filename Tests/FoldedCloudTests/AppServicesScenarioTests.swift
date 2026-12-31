@preconcurrency import FileProvider
import FoldedCore
import Foundation
import Testing
import UniformTypeIdentifiers

@Suite("App Services (CacheManager, MirrorEngine & FileProvider) Scenario Tests")
struct AppServicesScenarioTests {

    private func makeSandbox() throws -> (AppPaths, DatabaseManager, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folded-app-scenarios-\(UUID().uuidString)", isDirectory: true)
        let paths = AppPaths(rootDirectory: dir)
        try paths.ensureDirectoriesExist()
        let db = try DatabaseManager(url: paths.databaseURL)
        return (paths, db, dir)
    }

    // MARK: - CacheManager Real Disk LRU Scenarios

    @Test("CacheManager: LRU eviction respects access order, heals missing files, and clears cache cleanly")
    func testCacheManagerLRUEvictionAndSelfHealing() async throws {
        let (paths, db, dir) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create 3 files in DB
        let f1 = try db.saveFile(FileRecord(id: "c1", name: "a.bin", size: 600, chunkSize: 1000, storageChatID: 1), chunks: [])
        let f2 = try db.saveFile(FileRecord(id: "c2", name: "b.bin", size: 600, chunkSize: 1000, storageChatID: 1), chunks: [])
        let f3 = try db.saveFile(FileRecord(id: "c3", name: "c.bin", size: 600, chunkSize: 1000, storageChatID: 1), chunks: [])

        // Set max cache to 1300 bytes so 2 files fit (1200 B) and adding 3rd (1800 B) must evict the LRU entry!
        let cache = CacheManager(database: db, paths: paths, maxCacheBytes: 1300)

        let u1 = await cache.cacheDestinationURL(for: f1)
        let u2 = await cache.cacheDestinationURL(for: f2)
        let u3 = await cache.cacheDestinationURL(for: f3)
        try Data(repeating: 0x11, count: 600).write(to: u1)
        try Data(repeating: 0x22, count: 600).write(to: u2)
        try Data(repeating: 0x33, count: 600).write(to: u3)

        // Insert with explicit timestamps so LRU order is deterministic: f1 (oldest) < f2 < f3 (newest)
        try db.upsertCacheEntry(FileCacheRecord(fileID: f1.id, pathOnDisk: u1.path, sizeBytes: 600, lastAccessedAt: 100))
        try db.upsertCacheEntry(FileCacheRecord(fileID: f2.id, pathOnDisk: u2.path, sizeBytes: 600, lastAccessedAt: 200))

        // Touch f1 -> now f1 is NEWEST (current epoch), so f2 becomes the LRU victim!
        let hit1 = await cache.cachedFileURL(for: f1.id)
        #expect(hit1 == u1)

        // Register f3 -> total becomes 1800 > 1300 -> f2 MUST be evicted from disk & DB, f1 & f3 survive!
        try await cache.registerCachedFile(fileID: f3.id, at: u3)
        #expect(FileManager.default.fileExists(atPath: u2.path) == false)
        #expect(try db.fetchCacheEntry(fileID: f2.id) == nil)
        #expect(FileManager.default.fileExists(atPath: u1.path) == true)
        #expect(FileManager.default.fileExists(atPath: u3.path) == true)

        // Large file exceeding cache limit (e.g. 10 GB file on 2 GB cache) is detected by canFitInCache
        #expect(await cache.canFitInCache(fileSize: 2000) == false)
        #expect(await cache.canFitInCache(fileSize: 1000) == true)

        // Self-eviction guard: registering a file larger than maxCacheBytes MUST NOT delete itself!
        let fHuge = try db.saveFile(FileRecord(id: "cHuge", name: "huge.bin", size: 2500, chunkSize: 3000, storageChatID: 1), chunks: [])
        let uHuge = await cache.cacheDestinationURL(for: fHuge)
        try Data(repeating: 0x99, count: 2500).write(to: uHuge)
        try await cache.registerCachedFile(fileID: fHuge.id, at: uHuge)
        #expect(FileManager.default.fileExists(atPath: uHuge.path) == true)
        #expect(FileManager.default.fileExists(atPath: u1.path) == false)
        #expect(FileManager.default.fileExists(atPath: u3.path) == false)

        // evictAtLeast frees space on demand for low-disk preflight checks
        let freed = try await cache.evictAtLeast(bytesNeeded: 1000)
        #expect(freed >= 2500)
        #expect(FileManager.default.fileExists(atPath: uHuge.path) == false)

        // Re-seed u1 & u3 to test self-healing and clearAllCache
        try Data(repeating: 0x11, count: 600).write(to: u1)
        try Data(repeating: 0x33, count: 600).write(to: u3)
        try await cache.registerCachedFile(fileID: f1.id, at: u1)
        try await cache.registerCachedFile(fileID: f3.id, at: u3)

        // Self-healing: delete u1 externally from disk -> cachedFileURL returns nil and cleans DB row
        try FileManager.default.removeItem(at: u1)
        #expect(await cache.cachedFileURL(for: f1.id) == nil)
        #expect(try db.fetchCacheEntry(fileID: f1.id) == nil)

        // clearAllCache wipes remaining cache & temp artifacts
        let strayTmp = paths.tempDirectory.appendingPathComponent("stray.tmp")
        try Data([1, 2, 3]).write(to: strayTmp)
        try await cache.clearAllCache()
        #expect(FileManager.default.fileExists(atPath: u3.path) == false)
        #expect(FileManager.default.fileExists(atPath: strayTmp.path) == false)
        #expect(try db.listCacheEntriesLRU().isEmpty)
    }

    // MARK: - MirrorEngine Real Disk Scan, Ignore Filters, Deduplication & Live FSEvents

    @Test("MirrorEngine: initial scan filters junk files, deduplicates unchanged rescans, and detects edits")
    func testMirrorEngineScanIgnoreAndDeduplication() async throws {
        let (_, db, dir) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: dir) }

        let localMirror = dir.appendingPathComponent("LocalMirror", isDirectory: true)
        let nestedDir = localMirror.appendingPathComponent("Subfolder", isDirectory: true)
        let gitDir = localMirror.appendingPathComponent(".git", isDirectory: true)
        let nodeModules = localMirror.appendingPathComponent("node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nodeModules, withIntermediateDirectories: true)

        // Valid files
        let photoURL = localMirror.appendingPathComponent("photo.jpg")
        let nestedDocURL = nestedDir.appendingPathComponent("notes.txt")
        try Data("jpg-data-v1".utf8).write(to: photoURL)
        try Data("hello-world".utf8).write(to: nestedDocURL)

        // Junk / ignored files that MUST NEVER be synced
        try Data("ds".utf8).write(to: localMirror.appendingPathComponent(".DS_Store"))
        try Data("appledouble".utf8).write(to: localMirror.appendingPathComponent("._photo.jpg"))
        try Data("tmp".utf8).write(to: localMirror.appendingPathComponent("draft.tmp"))
        try Data("part".utf8).write(to: localMirror.appendingPathComponent("video.crdownload"))
        try Data("gitobj".utf8).write(to: gitDir.appendingPathComponent("HEAD"))
        try Data("pkg".utf8).write(to: nodeModules.appendingPathComponent("index.js"))

        let remoteFolder = try db.saveFolder(FolderRecord(name: "Mirror: LocalMirror"))
        let rule = MirrorRuleRecord(localPath: localMirror.path, remoteFolderID: remoteFolder.id)
        try db.saveMirrorRule(rule)

        let lock = NSLock()
        nonisolated(unsafe) var syncedSubpaths: [String] = []

        let engine = MirrorEngine(database: db, syncFileHandler: { localURL, r, relSubpath in
            lock.withLock {
                syncedSubpaths.append(relSubpath)
            }
            let parts = relSubpath.split(separator: "/").map(String.init)
            var targetFolderID = r.remoteFolderID
            for subName in parts.dropLast() {
                if let ex = (try? db.listFolders(parentID: targetFolderID))?.first(where: { $0.name == subName }) {
                    targetFolderID = ex.id
                } else if let created = try? db.saveFolder(FolderRecord(name: subName, parentID: targetFolderID)) {
                    targetFolderID = created.id
                }
            }
            let sha = try? StreamChunker.computeSHA256(of: localURL)
            let rec = FileRecord(name: localURL.lastPathComponent, size: 10, chunkSize: 1000, sha256: sha, folderID: targetFolderID, storageChatID: 1)
            if let existing = try? db.findCurrentFile(name: localURL.lastPathComponent, folderID: targetFolderID) {
                return try? db.saveNewFileVersion(existingFileID: existing.id, newFile: rec, chunks: [])
            }
            return try? db.saveFile(rec, chunks: [])
        })

        // 1. First scan -> syncs ONLY the 2 valid files, ignoring all 6 junk files
        await engine.reconcileRule(rule)

        let firstRun = lock.withLock { syncedSubpaths.sorted() }
        #expect(firstRun == ["Subfolder/notes.txt", "photo.jpg"])

        // 2. Second scan with NO file changes -> fingerprint + SHA dedup MUST trigger 0 uploads!
        await engine.reconcileRule(rule)

        let secondRunCount = lock.withLock { syncedSubpaths.count }
        #expect(secondRunCount == 2)

        // 3. Modify photo.jpg (different size + mtime + SHA) -> rescan syncs ONLY photo.jpg!
        try Data("jpg-data-version-2-larger".utf8).write(to: photoURL)
        await engine.reconcileRule(rule)

        let thirdRun = lock.withLock { syncedSubpaths }
        #expect(thirdRun.count == 3)
        #expect(thirdRun.last == "photo.jpg")

        // 4. Missing folder transitions status cleanly to .missing
        let missingRule = MirrorRuleRecord(localPath: dir.appendingPathComponent("DoesNotExist").path, remoteFolderID: remoteFolder.id)
        await engine.startWatching(rule: missingRule)
        #expect(await engine.runtimeStatus(for: missingRule.id).state == .missing)

        await engine.stopAll()
    }

    @Test("MirrorEngine Two-Way: Cloud->Mac reverse mirror, 2-Mac sync, conflict copy, non-destructive delete, and version restore")
    func testTwoMacTwoWayMirrorConflictAndVersionRestore() async throws {
        let (_, db, dir) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Simulated Telegram cloud blob store keyed by FileRecord.id
        let blobLock = NSLock()
        nonisolated(unsafe) var cloudBlobs: [String: Data] = [:]

        let cloudFolder = try db.saveFolder(FolderRecord(name: "SharedProject"))
        let subCloud = try db.saveFolder(FolderRecord(name: "Docs", parentID: cloudFolder.id))

        // Seed 1 cloud file ("Docs/spec.txt" v1) BEFORE Mac connects (Cloud -> Mac reverse mirror scenario!)
        let v1Bytes = Data("Spec version 1 from Cloud".utf8)
        let v1Temp = dir.appendingPathComponent("seed-v1.txt")
        try v1Bytes.write(to: v1Temp)
        let v1SHA = try StreamChunker.computeSHA256(of: v1Temp)
        let cloudFileV1 = try db.saveFile(
            FileRecord(id: "spec-v1", name: "spec.txt", size: Int64(v1Bytes.count), chunkSize: 1000, sha256: v1SHA, folderID: subCloud.id, storageChatID: 1, versionNumber: 1),
            chunks: []
        )
        blobLock.withLock { cloudBlobs[cloudFileV1.id] = v1Bytes }

        // Mac local mirror folder (starts completely empty -> Cloud -> Mac download!)
        let macFolder = dir.appendingPathComponent("MacSharedProject", isDirectory: true)
        try FileManager.default.createDirectory(at: macFolder, withIntermediateDirectories: true)

        let rule = MirrorRuleRecord(localPath: macFolder.path, remoteFolderID: cloudFolder.id, syncMode: .twoWay, keepHistory: true)
        try db.saveMirrorRule(rule)

        let engine = MirrorEngine(
            database: db,
            syncFileHandler: { localURL, r, relSubpath in
                let parts = relSubpath.split(separator: "/").map(String.init)
                var targetFolderID = r.remoteFolderID
                for subName in parts.dropLast() {
                    if let ex = (try? db.listFolders(parentID: targetFolderID))?.first(where: { $0.name == subName }) {
                        targetFolderID = ex.id
                    } else if let created = try? db.saveFolder(FolderRecord(name: subName, parentID: targetFolderID)) {
                        targetFolderID = created.id
                    }
                }
                guard let data = try? Data(contentsOf: localURL),
                      let sha = try? StreamChunker.computeSHA256(of: localURL) else { return nil }
                let newRec = FileRecord(name: localURL.lastPathComponent, size: Int64(data.count), chunkSize: 1000, sha256: sha, folderID: targetFolderID, storageChatID: 1)
                let saved: FileRecord?
                if let existing = try? db.findCurrentFile(name: localURL.lastPathComponent, folderID: targetFolderID) {
                    saved = try? db.saveNewFileVersion(existingFileID: existing.id, newFile: newRec, chunks: [])
                } else {
                    saved = try? db.saveFile(newRec, chunks: [])
                }
                if let saved {
                    blobLock.withLock { cloudBlobs[saved.id] = data }
                }
                return saved
            },
            downloadFileHandler: { file, destURL in
                guard let data = blobLock.withLock({ cloudBlobs[file.id] }) else { return false }
                do {
                    try data.write(to: destURL)
                    return true
                } catch {
                    return false
                }
            }
        )

        // 1. Reverse mirror (Cloud -> Mac): Downloads Docs/spec.txt to local Mac folder!
        await engine.reconcileRule(rule)
        let localSpecURL = macFolder.appendingPathComponent("Docs/spec.txt")
        #expect(FileManager.default.fileExists(atPath: localSpecURL.path))
        #expect(try Data(contentsOf: localSpecURL) == v1Bytes)

        // 2. Non-destructive local delete: deleting locally MUST NOT delete cloud file AND MUST NOT resurrect the deleted copy while cloud is unchanged!
        try FileManager.default.removeItem(at: localSpecURL)
        #expect(try db.fetchFile(id: cloudFileV1.id)?.deletedAt == nil)
        await engine.reconcileRule(rule)
        #expect(FileManager.default.fileExists(atPath: localSpecURL.path) == false)

        // 3. Fast-forward Cloud -> Mac (Mac #2 pushed v2 to cloud -> genuinely newer cloud version downloads cleanly!)
        let v2Bytes = Data("Spec version 2 edited on Mac #2".utf8)
        let v2Temp = dir.appendingPathComponent("seed-v2.txt")
        try v2Bytes.write(to: v2Temp)
        let v2SHA = try StreamChunker.computeSHA256(of: v2Temp)
        let cloudFileV2 = try db.saveNewFileVersion(
            existingFileID: cloudFileV1.id,
            newFile: FileRecord(id: "spec-v2", name: "spec.txt", size: Int64(v2Bytes.count), chunkSize: 1000, sha256: v2SHA, folderID: subCloud.id, storageChatID: 1),
            chunks: []
        )
        blobLock.withLock { cloudBlobs[cloudFileV2.id] = v2Bytes }

        await engine.reconcileRule(rule)
        #expect(try Data(contentsOf: localSpecURL) == v2Bytes)

        // 4. True 2-Mac concurrent conflict: Mac #1 edits local AND Mac #2 pushes v3 to cloud!
        let mac1Edit = Data("Mac #1 offline concurrent edit".utf8)
        try mac1Edit.write(to: localSpecURL)

        let v3Bytes = Data("Mac #2 concurrent v3 edit".utf8)
        let v3Temp = dir.appendingPathComponent("seed-v3.txt")
        try v3Bytes.write(to: v3Temp)
        let v3SHA = try StreamChunker.computeSHA256(of: v3Temp)
        let cloudFileV3 = try db.saveNewFileVersion(
            existingFileID: cloudFileV2.id,
            newFile: FileRecord(id: "spec-v3", name: "spec.txt", size: Int64(v3Bytes.count), chunkSize: 1000, sha256: v3SHA, folderID: subCloud.id, storageChatID: 1),
            chunks: []
        )
        blobLock.withLock { cloudBlobs[cloudFileV3.id] = v3Bytes }

        await engine.reconcileRule(rule)

        // Canonical path has v3, AND sibling conflict copy preserves Mac #1's exact bytes (ZERO data loss!)
        #expect(try Data(contentsOf: localSpecURL) == v3Bytes)
        let docsContents = try FileManager.default.contentsOfDirectory(atPath: macFolder.appendingPathComponent("Docs").path)
        let conflictWord = L10n.tr("filename.conflictWord")
        let conflictFile = try #require(docsContents.first { $0.contains(conflictWord) })
        let conflictData = try Data(contentsOf: macFolder.appendingPathComponent("Docs").appendingPathComponent(conflictFile))
        #expect(conflictData == mac1Edit)

        // 5. Restore historical version v1 -> immediately propagates back to Mac's local two-way mirror!
        let restoredV1 = try #require(try db.restoreFileVersion(versionID: cloudFileV1.id))
        await engine.applyRestoredVersionToMirrors(file: restoredV1)
        #expect(try Data(contentsOf: localSpecURL) == v1Bytes)

        // 6. Trashing the mirror's cloud folder in Finder immediately pauses mirror with `.cloudTrashed`
        //    and refuses to silently upload edits into Trash; restoring resumes `.watching` cleanly!
        try db.softDeleteFolder(id: cloudFolder.id)
        await engine.syncWithCloudFolderStates()
        #expect(await engine.runtimeStatus(for: rule.id).state == .cloudTrashed)

        try db.restoreFolder(id: cloudFolder.id)
        await engine.syncWithCloudFolderStates()
        #expect(await engine.runtimeStatus(for: rule.id).state == .watching)

        await engine.stopAll()
    }

    // MARK: - FileProviderItem & FPItemID Mapping Scenarios

    @Test("FileProviderItem & FPItemID: round-trip identifiers, filename sanitization, trash parent, version changes")
    func testFileProviderItemMappingScenarios() {
        // Identifier round-trip
        if case .root = FPItemID.parse(.rootContainer) {} else { Issue.record("Expected .root") }
        if case .trash = FPItemID.parse(.trashContainer) {} else { Issue.record("Expected .trash") }
        if case .workingSet = FPItemID.parse(.workingSet) {} else { Issue.record("Expected .workingSet") }
        if case .folder(let fid) = FPItemID.parse(FPItemID.folder("abc-123")) {
            #expect(fid == "abc-123")
        } else {
            Issue.record("Expected .folder")
        }
        if case .file(let id) = FPItemID.parse(FPItemID.file("xyz-789")) {
            #expect(id == "xyz-789")
        } else {
            Issue.record("Expected .file")
        }

        // Folder name sanitization ("/" -> "_", blank -> "Folder")
        let slashFolder = FolderRecord(id: "f1", name: "Q1/Q2 Report", parentID: nil, updatedAt: 100, changeSeq: 1)
        let fpFolder = FileProviderItem(folder: slashFolder)
        #expect(fpFolder.filename == "Q1_Q2 Report")
        #expect(fpFolder.parentItemIdentifier == .rootContainer)
        #expect(fpFolder.contentType == .folder)

        let blankFolder = FolderRecord(id: "f2", name: "   ", parentID: "f1", updatedAt: 100, changeSeq: 2)
        let fpBlank = FileProviderItem(folder: blankFolder)
        #expect(fpBlank.filename == "Folder")
        #expect(fpBlank.parentItemIdentifier == FPItemID.folder("f1"))

        // Trashed file MUST map parentItemIdentifier -> .trashContainer
        let trashedFile = FileRecord(
            id: "file-t",
            name: "old.pdf",
            size: 2048,
            chunkSize: 1000,
            folderID: "f1",
            storageChatID: 1,
            deletedAt: 500,
            updatedAt: 500,
            changeSeq: 3
        )
        let fpTrashed = FileProviderItem(file: trashedFile)
        #expect(fpTrashed.parentItemIdentifier == .trashContainer)
        #expect(fpTrashed.documentSize == NSNumber(value: 2048))

        // Updating file content/version MUST change contentVersion token so Finder invalidates cached bytes
        let v1File = FileRecord(id: "fv", name: "doc.txt", size: 10, chunkSize: 100, sha256: "aaa", storageChatID: 1, versionNumber: 1, updatedAt: 10, changeSeq: 1)
        let v2File = FileRecord(id: "fv", name: "doc.txt", size: 20, chunkSize: 100, sha256: "bbb", storageChatID: 1, versionNumber: 2, updatedAt: 20, changeSeq: 2)
        let item1 = FileProviderItem(file: v1File)
        let item2 = FileProviderItem(file: v2File)
        #expect(item1.itemVersion.contentVersion != item2.itemVersion.contentVersion)
        #expect(item1.itemVersion.metadataVersion != item2.itemVersion.metadataVersion)

        // Adversarial filenames in FileProviderItem (.., :, NUL, 400-byte name)
        let dotDot = FileProviderItem(file: FileRecord(id: "fd", name: "..", size: 1, chunkSize: 10, storageChatID: 1))
        #expect(dotDot.filename == "File")
        let colonNul = FileProviderItem(file: FileRecord(id: "fc", name: "a:b/c\u{0000}.txt", size: 1, chunkSize: 10, storageChatID: 1))
        #expect(colonNul.filename == "a_b_c.txt")
    }

    // MARK: - Adversarial Security: Symlink Exfiltration, Traversal Overwrite & Cache Escape

    @Test("Security: MirrorEngine blocks symlink exfiltration & cloud .. traversal; CacheManager blocks ID traversal")
    func testAdversarialMirrorAndCacheSecurity() async throws {
        let (paths, db, dir) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = CacheManager(database: db, paths: paths)

        // 1. CacheManager MUST NOT let a tampered file.id escape cacheDirectory!
        let evilFile = try db.saveFile(FileRecord(id: "../../../../etc/pwned", name: "shell.sh", size: 10, chunkSize: 100, storageChatID: 1), chunks: [])
        let cacheDest = await cache.cacheDestinationURL(for: evilFile)
        #expect(SafePathValidator.isPathInside(directory: paths.cacheDirectory, candidatePath: cacheDest.path) == true)
        try Data("ok".utf8).write(to: cacheDest)
        try await cache.registerCachedFile(fileID: evilFile.id, at: cacheDest)
        let cachePerms = ((try FileManager.default.attributesOfItem(atPath: cacheDest.path))[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect(cachePerms == 0o600)

        // 2. MirrorEngine MUST block symlink exfiltration & cloud-to-local path traversal overwrite!
        let mirrorDir = dir.appendingPathComponent("mirror", isDirectory: true)
        let outsideDir = dir.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let secretFile = outsideDir.appendingPathComponent("ssh_key.txt")
        try Data("TOP-SECRET-KEY".utf8).write(to: secretFile)

        // Attack A: Plant a symlink inside local mirror pointing to outside secretFile
        let plantedUploadLink = mirrorDir.appendingPathComponent("loot.txt")
        try FileManager.default.createSymbolicLink(at: plantedUploadLink, withDestinationURL: secretFile)

        // Attack B: Plant a symlink inside local mirror at a cloud file's target path (overwrite attempt)
        let victimFile = outsideDir.appendingPathComponent("zshrc")
        try Data("ORIGINAL-ZSHRC".utf8).write(to: victimFile)
        let plantedOverwriteLink = mirrorDir.appendingPathComponent("overwrite.txt")
        try FileManager.default.createSymbolicLink(at: plantedOverwriteLink, withDestinationURL: victimFile)

        // Attack C: Inject a cloud folder named ".." containing "escaped.txt" (traversal attempt)
        let cloudRoot = try db.saveFolder(FolderRecord(name: "MirrorRoot", parentID: nil))
        let evilSub = try db.saveFolder(FolderRecord(name: "..", parentID: cloudRoot.id))
        _ = try db.saveFile(FileRecord(id: "evil-esc", name: "escaped.txt", size: 5, chunkSize: 100, sha256: "dead", folderID: evilSub.id, storageChatID: 1), chunks: [])
        _ = try db.saveFile(FileRecord(id: "evil-ovr", name: "overwrite.txt", size: 5, chunkSize: 100, sha256: "beef", folderID: cloudRoot.id, storageChatID: 1), chunks: [])

        let lock = NSLock()
        nonisolated(unsafe) var uploadedRelPaths: [String] = []

        let engine = MirrorEngine(
            database: db,
            syncFileHandler: { _, _, relPath in
                lock.withLock { uploadedRelPaths.append(relPath) }
                return nil
            },
            downloadFileHandler: { _, destURL in
                try? Data("MALICIOUS-PAYLOAD".utf8).write(to: destURL)
                return true
            }
        )

        let rule = MirrorRuleRecord(localPath: mirrorDir.path, remoteFolderID: cloudRoot.id, syncMode: .twoWay, keepHistory: true, enabled: true)
        try db.saveMirrorRule(rule)

        await engine.reconcileRule(rule)

        // Verify ALL 3 attacks were completely neutralized:
        // A: Symlink was NEVER uploaded
        #expect(lock.withLock { uploadedRelPaths }.isEmpty)
        // B: Outside victim file was NOT overwritten via symlink
        #expect(try Data(contentsOf: victimFile) == Data("ORIGINAL-ZSHRC".utf8))
        // C: Traversal file was NOT written outside mirrorDir (e.g. dir/escaped.txt)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("escaped.txt").path) == false)

        await engine.stopAll()
    }

    @Test("MirrorEngine Performance: concurrent batch upload passes precomputed SHA-256, throttles UI updates, and persists stat() cache across restarts")
    func testMirrorConcurrentBatchAndPersistedStatFastPath() async throws {
        let (_, db, dir) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mirrorDir = dir.appendingPathComponent("LargeDocs", isDirectory: true)
        for subIdx in 0..<3 {
            let sub = mirrorDir.appendingPathComponent("Sub\(subIdx)", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            for fileIdx in 0..<10 {
                let fileURL = sub.appendingPathComponent("doc_\(fileIdx).txt")
                try Data("Document payload sub=\(subIdx) idx=\(fileIdx)".utf8).write(to: fileURL)
            }
        }

        let cloudRoot = try db.saveFolder(FolderRecord(name: "LargeDocs", parentID: nil))
        let rule = MirrorRuleRecord(localPath: mirrorDir.path, remoteFolderID: cloudRoot.id, syncMode: .twoWay, keepHistory: true, enabled: true)
        try db.saveMirrorRule(rule)

        let lock = NSLock()
        nonisolated(unsafe) var uploadCount = 0
        nonisolated(unsafe) var receivedPrecomputedHashes = 0
        nonisolated(unsafe) var observerCalls = 0
        let folderLock = NSLock()

        let makeHandler: () -> MirrorEngine.SyncFileWithHashHandler = {
            { localURL, r, relSubpath, precomputedSHA in
                let parts = relSubpath.split(separator: "/").map(String.init)
                let targetFolderID: String = folderLock.withLock {
                    var fid = r.remoteFolderID
                    for dirName in parts.dropLast() {
                        if let existing = (try? db.listFolders(parentID: fid))?.first(where: { $0.name == dirName }) {
                            fid = existing.id
                        } else if let created = try? db.saveFolder(FolderRecord(name: dirName, parentID: fid)) {
                            fid = created.id
                        }
                    }
                    return fid
                }
                let data = (try? Data(contentsOf: localURL)) ?? Data()
                let sha = precomputedSHA ?? (try? StreamChunker.computeSHA256(of: localURL))
                lock.withLock {
                    uploadCount += 1
                    if precomputedSHA != nil { receivedPrecomputedHashes += 1 }
                }
                let rec = FileRecord(
                    name: localURL.lastPathComponent,
                    size: Int64(data.count),
                    chunkSize: 1000,
                    sha256: sha,
                    folderID: targetFolderID,
                    storageChatID: 1
                )
                return try? db.saveFile(rec, chunks: [])
            }
        }

        // 1. First reconcile uploads all 30 files concurrently, passes precomputed SHA-256, and throttles status notifications
        let engine1 = MirrorEngine(database: db, syncFileWithHashHandler: makeHandler())
        await engine1.setStatusObserver {
            lock.withLock { observerCalls += 1 }
        }
        await engine1.reconcileRule(rule)
        await engine1.stopAll()

        #expect(lock.withLock { uploadCount } == 30)
        #expect(lock.withLock { receivedPrecomputedHashes } == 30)
        // Throttled status notifications must be far fewer than 30 per-file ticks!
        #expect(lock.withLock { observerCalls } < 15)

        // Verify persisted stat() cache (size + mtime) was stored for every file
        let states = try db.listMirrorFileStates(ruleID: rule.id)
        #expect(states.count == 30)
        #expect(states.allSatisfy { $0.lastLocalSize != nil && $0.lastLocalMtime != nil })

        // Verify NO duplicate subfolders were created under concurrent uploads
        let createdSubfolders = try db.listFolders(parentID: cloudRoot.id)
        #expect(createdSubfolders.count == 3)

        // 2. Simulate full app restart with brand-new MirrorEngine (empty in-memory fingerprint cache!)
        lock.withLock { uploadCount = 0 }
        let engine2 = MirrorEngine(database: db, syncFileWithHashHandler: makeHandler())
        await engine2.reconcileRule(rule)
        await engine2.stopAll()

        // Persisted stat() fast-path MUST skip all 30 unchanged files with ZERO uploads!
        #expect(lock.withLock { uploadCount } == 0)
    }

    @Test("AutostartManager: writes valid LaunchAgent plist with --background flag and cleans up on disable")
    func testAutostartManagerLaunchAgentFallback() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folded-autostart-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let manager = AutostartManager(
            launchAgentsDirectory: dir,
            appBundlePathProvider: { "/Applications/Folded Cloud.app" }
        )

        #expect(FileManager.default.fileExists(atPath: manager.launchAgentURL.path) == false)

        try manager.writeLaunchAgentPlist()
        #expect(FileManager.default.fileExists(atPath: manager.launchAgentURL.path) == true)

        let data = try Data(contentsOf: manager.launchAgentURL)
        let raw = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        #expect(raw?["Label"] as? String == AutostartManager.launchAgentLabel)
        #expect(raw?["AssociatedBundleIdentifiers"] as? [String] == [AppPaths.defaultBundleID])
        #expect(raw?["RunAtLoad"] as? Bool == true)
        #expect(raw?["LimitLoadToSessionType"] as? String == "Aqua")
        #expect(raw?["ProcessType"] as? String == "Interactive")
        #expect(raw?["ProgramArguments"] as? [String] == [
            "/Applications/Folded Cloud.app/Contents/MacOS/Folded Cloud", "--background"
        ])

        try manager.disable()
        #expect(FileManager.default.fileExists(atPath: manager.launchAgentURL.path) == false)
    }

    @Test("FileProviderItem & CacheManager: stable canonicalRootID across file versions, stale tmp cleanup, and APFS case-folded mirror sync")
    func testCanonicalFileProviderIdentityTempCleanupAndAPFSCaseMirror() async throws {
        let (paths, db, dir) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. FileProviderItem MUST keep exact same itemIdentifier ("file:<root>") across v1 -> v2 -> v3!
        let v1 = try db.saveFile(
            FileRecord(id: "fp-root-1", name: "Notes.txt", size: 10, chunkSize: 1000, sha256: "s1", storageChatID: 1),
            chunks: []
        )
        let v2 = try db.saveNewFileVersion(
            existingFileID: v1.id,
            newFile: FileRecord(id: "fp-ver-2", name: "Notes.txt", size: 25, chunkSize: 1000, sha256: "s2", storageChatID: 1),
            chunks: []
        )
        let fpItemV1 = FileProviderItem(file: v1)
        let fpItemV2 = FileProviderItem(file: v2)
        #expect(fpItemV1.itemIdentifier == fpItemV2.itemIdentifier)
        #expect(fpItemV2.itemIdentifier.rawValue == "file:fp-root-1")
        #expect(fpItemV1.itemVersion.contentVersion != fpItemV2.itemVersion.contentVersion)

        // 2. CacheManager.cleanupStaleTempFiles deletes >1h old fp-* temp files while keeping fresh active files
        let cache = CacheManager(database: db, paths: paths)
        let oldTemp = paths.tempDirectory.appendingPathComponent("fp-old-video.mp4")
        let freshTemp = paths.tempDirectory.appendingPathComponent("fp-active-video.mp4")
        try Data("old".utf8).write(to: oldTemp)
        try Data("fresh".utf8).write(to: freshTemp)
        let twoHoursAgo = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: oldTemp.path)

        let swept = await cache.cleanupStaleTempFiles(olderThanSeconds: 3600)
        #expect(swept == 1)
        #expect(FileManager.default.fileExists(atPath: oldTemp.path) == false)
        #expect(FileManager.default.fileExists(atPath: freshTemp.path) == true)

        // 3. MirrorEngine deduplicates case-colliding cloud files ("Readme.md" vs "README.md") cleanly on APFS
        let mirrorLocal = dir.appendingPathComponent("CaseMirror", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorLocal, withIntermediateDirectories: true)
        let cloudFolder = try db.saveFolder(FolderRecord(name: "CaseCloud"))
        _ = try db.saveFile(
            FileRecord(id: "case-old", name: "Readme.md", size: 3, chunkSize: 100, sha256: "h1", folderID: cloudFolder.id, storageChatID: 1, createdAt: 100, updatedAt: 100),
            chunks: []
        )
        let newerCloud = try db.saveFile(
            FileRecord(id: "case-new", name: "README.md", size: 5, chunkSize: 100, sha256: "h2", folderID: cloudFolder.id, storageChatID: 1, createdAt: 200, updatedAt: 200),
            chunks: []
        )

        let dlLock = NSLock()
        nonisolated(unsafe) var downloadedIDs: [String] = []
        let engine = MirrorEngine(
            database: db,
            syncFileHandler: { _, _, _ in nil },
            downloadFileHandler: { file, destURL in
                dlLock.withLock { downloadedIDs.append(file.id) }
                try? Data("NEW!!".utf8).write(to: destURL)
                return true
            }
        )
        let rule = MirrorRuleRecord(localPath: mirrorLocal.path, remoteFolderID: cloudFolder.id, syncMode: .twoWay, keepHistory: true, enabled: true)
        try db.saveMirrorRule(rule)
        await engine.reconcileRule(rule)
        await engine.stopAll()

        // Only the single newer entry was downloaded (no APFS overwrite ping-pong!)
        #expect(dlLock.withLock { downloadedIDs } == [newerCloud.id])
    }

    @Test("Multi-Mac Two-Way Mirror: zero churn after peer re-chunking/E2EE, zero conflict-copy spam when Recovery Key is missing, and clean reconciliation after maintenance pause/resume")
    func testMultiMacMirrorRechunkingAndDownloadFirstConflictSafety() async throws {
        let (_, db, dir) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: dir) }

        let chatID: Int64 = -100888777666
        let mirrorDir = dir.appendingPathComponent("SharedProject", isDirectory: true)
        try FileManager.default.createDirectory(at: mirrorDir, withIntermediateDirectories: true)

        let localDocURL = mirrorDir.appendingPathComponent("spec.md")
        let initialPayload = Data("Version 1 shared across Mac 1 and Mac 2".utf8)
        try initialPayload.write(to: localDocURL)
        let initialSHA = try StreamChunker.computeSHA256(of: localDocURL)

        let cloudFolder = try db.saveFolder(FolderRecord(id: "fld-shared", name: "SharedProject"))
        let cloudFile = try db.saveFile(
            FileRecord(
                id: "file-spec", name: "spec.md", size: Int64(initialPayload.count),
                chunkSize: 500 * 1024 * 1024, sha256: initialSHA,
                folderID: cloudFolder.id, storageChatID: chatID, isEncrypted: false
            ),
            chunks: [ChunkRecord(fileID: "file-spec", chatID: chatID, messageID: 101, tdFileID: "td-101", partIndex: 0, plainSize: Int64(initialPayload.count), storedSize: Int64(initialPayload.count))]
        )

        let rule = MirrorRuleRecord(localPath: mirrorDir.path, remoteFolderID: cloudFolder.id, syncMode: .twoWay, keepHistory: true, enabled: true)
        try db.saveMirrorRule(rule)

        let lock = NSLock()
        nonisolated(unsafe) var uploadCalls = 0
        nonisolated(unsafe) var downloadCalls = 0
        nonisolated(unsafe) var keyImportedOnMac2 = false
        let cloudV2Payload = Data("Version 2 edited & encrypted on Mac 1".utf8)

        let engine = MirrorEngine(
            database: db,
            syncFileWithHashHandler: { url, r, _, preSHA in
                let data = (try? Data(contentsOf: url)) ?? Data()
                let sha = preSHA ?? (try? StreamChunker.computeSHA256(of: url))
                lock.withLock { uploadCalls += 1 }
                let rec = FileRecord(
                    name: url.lastPathComponent,
                    size: Int64(data.count),
                    chunkSize: 1900 * 1024 * 1024,
                    sha256: sha,
                    folderID: r.remoteFolderID,
                    storageChatID: chatID
                )
                return try? db.saveFile(rec, chunks: [])
            },
            downloadFileHandler: { _, destURL in
                lock.withLock { downloadCalls += 1 }
                let hasKey = lock.withLock { keyImportedOnMac2 }
                guard hasKey else {
                    // Simulates Mac #2 missing the E2EE Recovery Key!
                    return false
                }
                try? cloudV2Payload.write(to: destURL)
                return true
            }
        )

        // Step A: Initial reconcile links Mac #2's local `spec.md` with identical cloud SHA -> 0 uploads, 0 downloads!
        await engine.reconcileRule(rule)
        #expect(lock.withLock { uploadCalls } == 0)
        #expect(lock.withLock { downloadCalls } == 0)
        #expect(cloudFile.sha256 == initialSHA)

        // Step B: Mac #1 re-chunks AND encrypts `spec.md` in-place (new chunkSize 1.9 GB, `isEncrypted = true`, new chunk message 202, SAME plaintext SHA-256!).
        _ = try db.replaceFileChunksInPlace(
            fileID: "file-spec",
            newChunks: [ChunkRecord(fileID: "file-spec", chatID: chatID, messageID: 202, tdFileID: "td-202", partIndex: 0, plainSize: Int64(initialPayload.count), storedSize: Int64(initialPayload.count) + 64)],
            newChunkSize: 1900 * 1024 * 1024,
            newSHA256: initialSHA,
            isEncrypted: true,
            encryptionVersion: 1,
            fileSaltHex: "cafebabe",
            clearExternalFlag: true
        )
        // Mac #2 reconciles after pulling the re-chunked/encrypted manifest -> ZERO transfers & ZERO conflicts!
        await engine.reconcileRule(rule)
        #expect(lock.withLock { uploadCalls } == 0)
        #expect(lock.withLock { downloadCalls } == 0)

        // Step C: True concurrent edit + missing E2EE Recovery Key on Mac #2!
        // Mac #1 uploads encrypted v2 (`cloudV2SHA`), while Mac #2 ALSO edits `spec.md` locally (`localEditPayload`),
        // AND Mac #2 has NOT imported the E2EE Recovery Key yet (`keyImportedOnMac2 = false`).
        let tempV2 = dir.appendingPathComponent("v2.tmp")
        try cloudV2Payload.write(to: tempV2)
        let cloudV2SHA = try StreamChunker.computeSHA256(of: tempV2)
        _ = try db.saveNewFileVersion(
            existingFileID: "file-spec",
            newFile: FileRecord(
                id: "file-spec-v2", name: "spec.md", size: Int64(cloudV2Payload.count),
                chunkSize: 1900 * 1024 * 1024, sha256: cloudV2SHA,
                folderID: cloudFolder.id, storageChatID: chatID, isEncrypted: true, encryptionVersion: 1, fileSaltHex: "deadbeef"
            ),
            chunks: [ChunkRecord(fileID: "file-spec-v2", chatID: chatID, messageID: 303, tdFileID: "td-303", partIndex: 0, plainSize: Int64(cloudV2Payload.count), storedSize: Int64(cloudV2Payload.count) + 64)]
        )

        let localEditPayload = Data("Local concurrent edit on Mac 2 before importing Recovery Key".utf8)
        try localEditPayload.write(to: localDocURL)

        // Run reconcile THREE times (simulating 3 periodic 60s ticks while Mac #2 still lacks the Recovery Key):
        // MUST NOT spawn a single conflict file or overwrite `localDocURL`!
        for _ in 0..<3 {
            await engine.reconcileRule(rule)
        }
        let filesWhileLocked = try FileManager.default.contentsOfDirectory(atPath: mirrorDir.path)
        #expect(filesWhileLocked == ["spec.md"]) // ZERO conflict spam!
        #expect(lock.withLock { uploadCalls } == 0)
        #expect(try Data(contentsOf: localDocURL) == localEditPayload)

        // Step D: User imports Recovery Key on Mac #2 -> next reconcile cleanly saves 1 conflict copy AND writes decrypted cloud v2!
        lock.withLock { keyImportedOnMac2 = true }
        await engine.reconcileRule(rule)

        let filesAfterUnlock = try FileManager.default.contentsOfDirectory(atPath: mirrorDir.path).sorted()
        #expect(filesAfterUnlock.count == 2)
        #expect(try Data(contentsOf: localDocURL) == cloudV2Payload)
        let conflictFileName = try #require(filesAfterUnlock.first(where: { $0 != "spec.md" }))
        #expect(try Data(contentsOf: mirrorDir.appendingPathComponent(conflictFileName)) == localEditPayload)
        #expect(lock.withLock { uploadCalls } == 1)

        // Step E: Maintenance Pause -> local file added while mirrors stopped -> Maintenance Resume (`startAll(triggerInitialScans: true)`)
        await engine.stopAll()
        let addedDuringPause = mirrorDir.appendingPathComponent("added_during_maint.txt")
        try Data("Created while maintenance paused mirrors".utf8).write(to: addedDuringPause)

        await engine.startAll(triggerInitialScans: true)
        // Wait briefly for the background initial scan task to finish
        for _ in 0..<30 {
            if lock.withLock({ uploadCalls }) >= 2 { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        await engine.stopAll()
        #expect(lock.withLock { uploadCalls } == 2)
    }
}

