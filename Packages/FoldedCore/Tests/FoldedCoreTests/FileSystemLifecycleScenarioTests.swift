import Foundation
import Testing
@testable import FoldedCore

@Suite("Filesystem Lifecycle, Versioning, Trash & Concurrency Scenario Tests")
struct FileSystemLifecycleScenarioTests {

    private func makeDB() throws -> (DatabaseManager, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("folded-fs-scenarios-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try DatabaseManager(url: dir.appendingPathComponent("fs.sqlite"))
        return (db, dir)
    }

    // MARK: - Nested Tree, Breadcrumbs, Rename, Move, Cycle Protection

    @Test("Nested folder tree: CRUD, breadcrumbs, rename, move, and cycle prevention")
    func testFolderTreeOperationsAndCycleGuard() throws {
        let (db, dir) = try makeDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let a = try db.saveFolder(FolderRecord(name: "Work"))
        let b = try db.saveFolder(FolderRecord(name: "2026", parentID: a.id))
        let c = try db.saveFolder(FolderRecord(name: "Contracts", parentID: b.id))
        let d = try db.saveFolder(FolderRecord(name: "Signed", parentID: c.id))
        let other = try db.saveFolder(FolderRecord(name: "Personal"))

        // Breadcrumb verification
        let path = try db.folderPath(for: d.id)
        #expect(path.map(\.name) == ["Work", "2026", "Contracts", "Signed"])

        // Cycle attempts: move into self, child, or deep descendant MUST be rejected
        #expect(try db.moveFolder(id: a.id, newParentID: a.id) == nil)
        #expect(try db.moveFolder(id: a.id, newParentID: b.id) == nil)
        #expect(try db.moveFolder(id: a.id, newParentID: d.id) == nil)
        // Duplicating a folder into itself or its own descendant MUST also be rejected
        #expect(try db.duplicateFolder(id: a.id, intoParentID: a.id) == nil)
        #expect(try db.duplicateFolder(id: a.id, intoParentID: d.id) == nil)

        // Valid move: move Contracts under Personal
        let moved = try db.moveFolder(id: c.id, newParentID: other.id)
        #expect(moved?.parentID == other.id)
        #expect(try db.folderPath(for: d.id).map(\.name) == ["Personal", "Contracts", "Signed"])

        // Rename updates FTS5 & logs activity
        let renamed = try db.renameFolder(id: d.id, newName: "ApprovedPDFs")
        #expect(renamed?.name == "ApprovedPDFs")
        let searchHits = try db.search(query: "ApprovedPDFs")
        #expect(searchHits.contains { $0.entityID == d.id && $0.entityType == .folder })
        let logs = try db.fetchActivityLog(itemID: d.id)
        #expect(logs.contains { $0.actionType == "RENAME" })
    }

    // MARK: - Versioning & FTS5 Consistency

    @Test("File versioning: v1 -> v2 -> v3 -> restore v1 maintains single current version and clean FTS5")
    func testFileVersioningLifecycle() throws {
        let (db, dir) = try makeDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let folder = try db.saveFolder(FolderRecord(name: "Designs"))
        let v1 = FileRecord(name: "logo-alpha.png", size: 1000, chunkSize: 1_900_000_000, folderID: folder.id, storageChatID: 77)
        let savedV1 = try db.saveFile(v1, chunks: [ChunkRecord(fileID: v1.id, chatID: 77, messageID: 1, partIndex: 0, plainSize: 1000, storedSize: 1000)])

        let v2Raw = FileRecord(name: "logo-beta.png", size: 2000, chunkSize: 1_900_000_000, folderID: folder.id, storageChatID: 77)
        let savedV2 = try db.saveNewFileVersion(existingFileID: savedV1.id, newFile: v2Raw, chunks: [ChunkRecord(fileID: v2Raw.id, chatID: 77, messageID: 2, partIndex: 0, plainSize: 2000, storedSize: 2000)])
        #expect(savedV2.versionNumber == 2)
        #expect(savedV2.versionOf == savedV1.id)

        let v3Raw = FileRecord(name: "logo-final.png", size: 3000, chunkSize: 1_900_000_000, folderID: folder.id, storageChatID: 77)
        let savedV3 = try db.saveNewFileVersion(existingFileID: savedV2.id, newFile: v3Raw, chunks: [ChunkRecord(fileID: v3Raw.id, chatID: 77, messageID: 3, partIndex: 0, plainSize: 3000, storedSize: 3000)])
        #expect(savedV3.versionNumber == 3)
        #expect(savedV3.versionOf == savedV1.id)

        // Only v3 is current & listed
        let listed = try db.listFiles(folderID: folder.id)
        #expect(listed.count == 1)
        #expect(listed.first?.id == savedV3.id)

        // History returns v3, v2, v1 descending
        let versions = try db.getFileVersions(fileID: savedV3.id)
        #expect(versions.map(\.versionNumber) == [3, 2, 1])
        #expect(versions.filter(\.isCurrentVersion).count == 1)

        // Restore v1 -> ONLY v1 is current, v3 is removed from FTS5, v1 is searchable
        let restored = try db.restoreFileVersion(versionID: savedV1.id)
        #expect(restored?.id == savedV1.id)
        #expect(restored?.isCurrentVersion == true)

        let afterRestoreVersions = try db.getFileVersions(fileID: savedV1.id)
        #expect(afterRestoreVersions.filter(\.isCurrentVersion).map(\.id) == [savedV1.id])

        // FTS5 must NOT leak old v3 name, and MUST find restored v1
        #expect(try db.search(query: "logo-final").isEmpty)
        #expect(try db.search(query: "logo-alpha").contains { $0.entityID == savedV1.id })

        // Deleting permanently removes all 3 versions and returns all 3 unreferenced Telegram chunks
        let unreferenced = try db.permanentlyDeleteFileWithVersions(id: savedV1.id)
        #expect(Set(unreferenced.map(\.messageID)) == [1, 2, 3])
        #expect(try db.getFileVersions(fileID: savedV1.id).isEmpty)
    }

    // MARK: - Trash, Orphan Promotion & Refcounted Chunk Deletion

    @Test("Trash & Restore: restoring a file from a still-trashed folder promotes it to root cleanly")
    func testRestoreFileOutOfTrashedFolderPromotesToRoot() throws {
        let (db, dir) = try makeDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let parent = try db.saveFolder(FolderRecord(name: "OldProject"))
        let doc = FileRecord(name: "important.pdf", size: 4096, chunkSize: 1_900_000_000, folderID: parent.id, storageChatID: 10)
        try db.saveFile(doc, chunks: [])

        // Soft-delete parent folder -> both parent and doc are trashed
        try db.softDeleteFolder(id: parent.id)
        #expect(try db.fetchFolder(id: parent.id)?.deletedAt != nil)
        #expect(try db.fetchFile(id: doc.id)?.deletedAt != nil)
        #expect(try db.listFiles(category: .all).isEmpty)

        // Restore ONLY the file while parent stays in Trash -> must promote to root so it's visible!
        try db.restoreDeletedFile(id: doc.id)
        let restoredDoc = try db.fetchFile(id: doc.id)
        #expect(restoredDoc?.deletedAt == nil)
        #expect(restoredDoc?.folderID == nil)
        #expect(try db.listFiles(folderID: nil).contains { $0.id == doc.id })
        #expect(try db.search(query: "important").contains { $0.entityID == doc.id })
    }

    @Test("Recursive duplication: deep folder tree, Russian copy naming, and chunk refcounting on delete")
    func testDeepFolderDuplicateAndChunkRefcounting() throws {
        let (db, dir) = try makeDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = try db.saveFolder(FolderRecord(name: "Photos"))
        let sub = try db.saveFolder(FolderRecord(name: "Summer", parentID: root.id))
        let img = FileRecord(name: "beach.jpg", size: 5000, chunkSize: 1_900_000_000, folderID: sub.id, storageChatID: 99)
        try db.saveFile(img, chunks: [ChunkRecord(fileID: img.id, chatID: 99, messageID: 555, partIndex: 0, plainSize: 5000, storedSize: 5000)])

        let readme = FileRecord(name: "README", size: 120, chunkSize: 1_900_000_000, folderID: root.id, storageChatID: 99)
        try db.saveFile(readme, chunks: [ChunkRecord(fileID: readme.id, chatID: 99, messageID: 556, partIndex: 0, plainSize: 120, storedSize: 120)])

        // Duplicate file multiple times in same folder to check unique copy naming
        let copyWord = L10n.tr("filename.copyWord")
        let dup1 = try #require(try db.duplicateFile(id: img.id, intoFolderID: sub.id))
        let dup2 = try #require(try db.duplicateFile(id: img.id, intoFolderID: sub.id))
        #expect(dup1.name == "beach (\(copyWord)).jpg")
        #expect(dup2.name == "beach (\(copyWord) 2).jpg")

        // Extensionless file duplicate
        let dupReadme = try #require(try db.duplicateFile(id: readme.id, intoFolderID: root.id))
        #expect(dupReadme.name == "README (\(copyWord))")

        // Duplicate entire nested folder tree
        let clonedRoot = try #require(try db.duplicateFolder(id: root.id, intoParentID: nil))
        #expect(clonedRoot.name == "Photos (\(copyWord))")

        // Stats of original vs clone match exact counts & bytes
        let origStats = try db.fetchFolderStats(folderID: root.id)
        let cloneStats = try db.fetchFolderStats(folderID: clonedRoot.id)
        #expect(origStats.folderCount == 1)
        #expect(origStats.fileCount == 5)
        #expect(origStats.totalBytes == 5000 * 3 + 120 * 2)
        #expect(cloneStats == origStats)

        // Permanently delete original tree -> Telegram messages 555 & 556 are STILL referenced by clonedRoot!
        let (deletedIDs1, unref1) = try db.permanentlyDeleteFolder(id: root.id)
        #expect(deletedIDs1.count == 5)
        #expect(unref1.isEmpty) // CRITICAL: shared chunks MUST NOT be deleted from Telegram!

        // Now permanently delete the cloned tree -> refcount reaches 0 -> both messages 555 & 556 returned!
        let (deletedIDs2, unref2) = try db.permanentlyDeleteFolder(id: clonedRoot.id)
        #expect(deletedIDs2.count == 5)
        #expect(Set(unref2.map(\.messageID)) == [555, 556])
    }

    // MARK: - Monotonic Change Sequence & Storage Stats

    @Test("ChangeSeq: strictly monotonic across all Finder-relevant mutations")
    func testMonotonicChangeSequenceForSyncAnchor() throws {
        let (db, dir) = try makeDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        var prev = try db.currentChangeSequence()
        let f1 = try db.saveFolder(FolderRecord(name: "A"))
        #expect(f1.changeSeq > prev)
        prev = f1.changeSeq

        let file = try db.saveFile(FileRecord(name: "a.txt", size: 10, chunkSize: 100, folderID: f1.id, storageChatID: 1), chunks: [])
        #expect(file.changeSeq > prev)
        prev = file.changeSeq

        let renamed = try #require(try db.renameFile(id: file.id, newName: "b.txt"))
        #expect(renamed.changeSeq > prev)
        prev = renamed.changeSeq

        let anchor = prev
        try db.softDeleteFile(id: file.id)
        let batch = try db.fetchChanges(since: anchor)
        #expect(batch.latestSeq > anchor)
        #expect(batch.files.contains { $0.id == file.id && $0.deletedAt != nil })

        let stats = try db.fetchStorageStats()
        #expect(stats.totalFolders == 1)
        #expect(stats.totalFiles == 0) // trashed
    }

    // MARK: - Concurrent SQLite WAL Stress Test

    @Test("Concurrency stress: 25 parallel readers & writers on SQLite WAL without busy failures")
    func testConcurrentWALStress() async throws {
        let (db, dir) = try makeDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = try db.saveFolder(FolderRecord(name: "ConcurrentRoot"))

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<15 {
                group.addTask {
                    let f = FileRecord(name: "file-\(i).txt", size: Int64(i * 100 + 1), chunkSize: 1024, folderID: root.id, storageChatID: 1)
                    try db.saveFile(f, chunks: [ChunkRecord(fileID: f.id, chatID: 1, messageID: Int64(1000 + i), partIndex: 0, plainSize: f.size, storedSize: f.size)])
                    try db.enqueueIPCJob(id: "job-\(i)", requestJSON: "{\"ping\":{}}")
                    _ = try db.claimPendingIPCJobs()
                    try db.completeIPCJob(id: "job-\(i)", responseJSON: "{\"ok\":{}}")
                }
            }
            for _ in 0..<10 {
                group.addTask {
                    for _ in 0..<10 {
                        _ = try db.listFiles(folderID: root.id)
                        _ = try db.fetchStorageStats()
                        _ = try db.currentChangeSequence()
                    }
                }
            }
            try await group.waitForAll()
        }

        let files = try db.listFiles(folderID: root.id)
        #expect(files.count == 15)
        let stats = try db.fetchFolderStats(folderID: root.id)
        #expect(stats.fileCount == 15)
    }
}

