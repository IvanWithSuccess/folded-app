@preconcurrency import FileProvider
import FoldedCore
import Foundation

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    let domain: NSFileProviderDomain
    private let paths: AppPaths
    private let database: DatabaseManager?
    private let ipcClient: AppGroupIPCClient?
    private let disconnectLock = NSLock()
    private var lastDisconnectAttempt: Date = .distantPast

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        let resolvedPaths = AppPaths.resolved()
        self.paths = resolvedPaths
        try? resolvedPaths.ensureDirectoriesExist()
        let db = try? DatabaseManager(url: resolvedPaths.databaseURL)
        self.database = db
        let lockURL = resolvedPaths.hostLockURL
        self.ipcClient = db.map { AppGroupIPCClient(database: $0, hostLockURL: lockURL) }
        super.init()
    }

    /// Checks whether `FoldedCloud.app` is currently running via kernel-managed `flock`.
    /// If the app crashed or was killed without calling `disconnect`, immediately disconnects
    /// the domain so Finder shows the native "Синхронизацию этих файлов можно выполнять, только если запущен Folded Cloud." banner.
    @discardableResult
    private func checkHostRunningOrDisconnect() -> Bool {
        guard let client = self.ipcClient, client.isHostRunning else {
            triggerHostOfflineDisconnect()
            return false
        }
        return true
    }

    private func triggerHostOfflineDisconnect() {
        let shouldDisconnect: Bool = disconnectLock.withLock {
            let now = Date()
            if now.timeIntervalSince(lastDisconnectAttempt) < 3.0 {
                return false
            }
            lastDisconnectAttempt = now
            return true
        }
        guard shouldDisconnect else { return }
        if let manager = NSFileProviderManager(for: domain) {
            manager.disconnect(
                reason: AppPaths.hostDisconnectedReason,
                options: .temporary
            ) { _ in }
        }
    }

    func invalidate() {}

    // MARK: - Item Lookup (Instant local SQLite WAL read)

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        switch FPItemID.parse(identifier) {
        case .root:
            progress.completedUnitCount = 1
            completionHandler(FileProviderItem.rootItem(), nil)
        case .trash:
            progress.completedUnitCount = 1
            completionHandler(FileProviderItem.trashItem(), nil)
        case .folder(let id):
            if let folder = try? database?.fetchFolder(id: id) {
                progress.completedUnitCount = 1
                completionHandler(FileProviderItem(folder: folder), nil)
            } else {
                completionHandler(nil, NSFileProviderError(.noSuchItem))
            }
        case .file(let id):
            if let file = try? database?.fetchCurrentVersionFile(idOrRootID: id) {
                progress.completedUnitCount = 1
                completionHandler(FileProviderItem(file: file), nil)
            } else {
                completionHandler(nil, NSFileProviderError(.noSuchItem))
            }
        default:
            completionHandler(nil, NSFileProviderError(.noSuchItem))
        }
        return progress
    }

    // MARK: - Enumeration

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        guard let database else {
            throw NSFileProviderError(.cannotSynchronize)
        }
        // If Host App crashed or was killed forcefully, immediately surface the native offline banner in Finder
        // while still returning cached local metadata so existing folders stay browsable (Google Drive behavior).
        _ = checkHostRunningOrDisconnect()
        return FileProviderEnumerator(containerID: containerItemIdentifier, database: database)
    }

    // MARK: - Materialize / Fetch Contents

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)

        guard case .file(let requestedID) = FPItemID.parse(itemIdentifier),
              let database,
              let file = try? database.fetchCurrentVersionFile(idOrRootID: requestedID) else {
            completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
            return progress
        }
        let fileID = file.id

        let fpItem = FileProviderItem(file: file)
        progress.totalUnitCount = max(1, file.size)

        // Zero-byte file fast path (skip for external/legacy v1 media whose size may be reported as 0 before download)
        if file.size == 0 && !file.isExternal {
            let emptyURL = paths.tempDirectory.appendingPathComponent("fp-\(UUID().uuidString)-\(fpItem.filename)")
            FileManager.default.createFile(atPath: emptyURL.path, contents: Data())
            progress.completedUnitCount = 1
            completionHandler(emptyURL, fpItem, nil)
            return progress
        }

        // Fast path: already materialized in shared App Group cache
        if let cacheEntry = try? database.fetchCacheEntry(fileID: fileID),
           FileManager.default.fileExists(atPath: cacheEntry.pathOnDisk) {
            // Update LRU timestamp asynchronously so opening a cached file NEVER blocks on SQLite's write lock!
            let dbRef = database
            Task.detached(priority: .background) {
                try? dbRef.touchCacheEntry(fileID: fileID)
            }
            let tempCopy = paths.tempDirectory.appendingPathComponent("fp-\(UUID().uuidString)-\(fpItem.filename)")
            do {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: cacheEntry.pathOnDisk), to: tempCopy)
                progress.completedUnitCount = progress.totalUnitCount
                completionHandler(tempCopy, fpItem, nil)
                return progress
            } catch {
                // Fall through to IPC download
            }
        }

        guard let client = self.ipcClient, checkHostRunningOrDisconnect() else {
            completionHandler(nil, nil, NSFileProviderError(.serverUnreachable))
            return progress
        }

        let destURL = paths.tempDirectory.appendingPathComponent("fp-\(UUID().uuidString)-\(fpItem.filename)")
        let progressBox = UncheckedSendableBox(value: progress)
        let completionBox = UncheckedSendableBox(value: completionHandler)

        let task = Task {
            do {
                let reply = try await client.send(
                    .fetchFile(fileID: fileID, destinationPath: destURL.path)
                ) { completed, total in
                    progressBox.value.totalUnitCount = max(1, total)
                    progressBox.value.completedUnitCount = min(completed, max(1, total))
                }
                if case .fileReady(let finalPath) = reply {
                    progressBox.value.completedUnitCount = progressBox.value.totalUnitCount
                    completionBox.value(URL(fileURLWithPath: finalPath), fpItem, nil)
                } else {
                    completionBox.value(nil, nil, NSFileProviderError(.serverUnreachable))
                }
            } catch is CancellationError {
                completionBox.value(nil, nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            } catch {
                NSLog("FoldedFileProvider fetchContents error for %@: %@", fileID, String(describing: error))
                if case IPCError.hostNotRunning = error {
                    self.triggerHostOfflineDisconnect()
                }
                if case IPCError.remoteError(let msg) = error,
                   msg == L10n.tr("error.cancelled") || msg.localizedCaseInsensitiveContains("cancel") || msg.localizedCaseInsensitiveContains("отмен") {
                    completionBox.value(nil, nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                } else {
                    completionBox.value(nil, nil, NSFileProviderError(.serverUnreachable))
                }
            }
        }

        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    // MARK: - Create Item (Drag & Drop Upload or New Folder in Finder)

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let parentFolderID: String?
        switch FPItemID.parse(itemTemplate.parentItemIdentifier) {
        case .folder(let id): parentFolderID = id
        default: parentFolderID = nil
        }

        let isFolder = itemTemplate.contentType == .folder
        let filename = itemTemplate.filename

        // Handle FPFS disk-import reconciliation (.mayAlreadyExist) without duplicate uploads or FP -1005 deadlocks
        if options.contains(.mayAlreadyExist), let database {
            if isFolder,
               let existingFolder = (try? database.listFolders(parentID: parentFolderID))?.first(where: { $0.name == filename }) {
                progress.completedUnitCount = 100
                completionHandler(FileProviderItem(folder: existingFolder), [], false, nil)
                return progress
            }
            if !isFolder,
               let existingFile = try? database.findCurrentFile(name: filename, folderID: parentFolderID) {
                progress.completedUnitCount = 100
                completionHandler(FileProviderItem(file: existingFile), [], false, nil)
                return progress
            }
        }

        guard let client = self.ipcClient, checkHostRunningOrDisconnect() else {
            completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
            return progress
        }
        let tempDir = self.paths.tempDirectory
        let progressBox = UncheckedSendableBox(value: progress)
        let completionBox = UncheckedSendableBox(value: completionHandler)

        if isFolder {
            let task = Task {
                do {
                    let reply = try await client.send(.createFolder(name: filename, parentFolderID: parentFolderID))
                    if case .folderCreated(let folder) = reply {
                        progressBox.value.completedUnitCount = 100
                        completionBox.value(FileProviderItem(folder: folder), [], false, nil)
                    } else {
                        completionBox.value(nil, [], false, NSFileProviderError(.serverUnreachable))
                    }
                } catch {
                    completionBox.value(nil, [], false, NSFileProviderError(.serverUnreachable))
                }
            }
            progress.cancellationHandler = { task.cancel() }
            return progress
        }

        guard let sourceURL = url else {
            completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
            return progress
        }

        let stagedURL = tempDir.appendingPathComponent("upload-\(UUID().uuidString)-\(filename)")
        do {
            try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
        } catch {
            completionHandler(nil, [], false, error)
            return progress
        }

        let task = Task {
            defer { try? FileManager.default.removeItem(at: stagedURL) }
            do {
                let reply = try await client.send(
                    .uploadFile(
                        sourcePath: stagedURL.path,
                        parentFolderID: parentFolderID,
                        fileName: filename,
                        replacingFileID: nil
                    )
                ) { completed, total in
                    progressBox.value.totalUnitCount = max(1, total)
                    progressBox.value.completedUnitCount = min(completed, max(1, total))
                }
                if case .fileCreated(let file) = reply {
                    progressBox.value.completedUnitCount = progressBox.value.totalUnitCount
                    completionBox.value(FileProviderItem(file: file), [], false, nil)
                } else {
                    completionBox.value(nil, [], false, NSFileProviderError(.serverUnreachable))
                }
            } catch is CancellationError {
                completionBox.value(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            } catch {
                if case IPCError.remoteError(let msg) = error,
                   msg == L10n.tr("error.cancelled") || msg.localizedCaseInsensitiveContains("cancel") || msg.localizedCaseInsensitiveContains("отмен") {
                    completionBox.value(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                } else {
                    completionBox.value(nil, [], false, NSFileProviderError(.serverUnreachable))
                }
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    // MARK: - Modify Item (Rename, Move, Trash, Content Update)

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let parsed = FPItemID.parse(item.itemIdentifier)
        let parentParsed = FPItemID.parse(item.parentItemIdentifier)
        let isTargetTrash = (item.parentItemIdentifier == .trashContainer)
        let filename = item.filename
        let hasContentsChange = changedFields.contains(.contents)
        let hasParentChange = changedFields.contains(.parentItemIdentifier)
        let hasNameChange = changedFields.contains(.filename)

        // Fast-path local metadata-only touches (e.g. Finder updating `.lastUsedDate` or `.extendedAttributes`
        // while previewing a file). Acknowledging them immediately from SQLite prevents FPFS from marking
        // items dirty/non-evictable ("Resource busy" on Remove Download).
        if !hasContentsChange && !hasParentChange && !hasNameChange {
            progress.completedUnitCount = progress.totalUnitCount
            switch parsed {
            case .folder(let id):
                if let folder = try? database?.fetchFolder(id: id) {
                    completionHandler(FileProviderItem(folder: folder), [], false, nil)
                } else {
                    completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
                }
            case .file(let id):
                if let file = try? database?.fetchCurrentVersionFile(idOrRootID: id) {
                    completionHandler(FileProviderItem(file: file), [], false, nil)
                } else {
                    completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
                }
            default:
                completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
            }
            return progress
        }

        guard let client = self.ipcClient, checkHostRunningOrDisconnect() else {
            completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
            return progress
        }
        let database = self.database
        let tempDir = self.paths.tempDirectory
        let progressBox = UncheckedSendableBox(value: progress)
        let completionBox = UncheckedSendableBox(value: completionHandler)

        let stagedURL: URL?
        if let newContents {
            let copy = tempDir.appendingPathComponent("modify-\(UUID().uuidString)-\(filename)")
            try? FileManager.default.copyItem(at: newContents, to: copy)
            stagedURL = copy
        } else {
            stagedURL = nil
        }

        let task = Task {
            defer {
                if let stagedURL { try? FileManager.default.removeItem(at: stagedURL) }
            }
            do {
                let isFolder: Bool
                let rawID: String
                switch parsed {
                case .folder(let id): (isFolder, rawID) = (true, id)
                case .file(let id): (isFolder, rawID) = (false, id)
                default:
                    completionBox.value(nil, [], false, NSFileProviderError(.noSuchItem))
                    return
                }

                if hasContentsChange, !isFolder, let stagedURL {
                    let parentID: String?
                    if case .folder(let pid) = parentParsed { parentID = pid } else { parentID = nil }
                    let currentTargetID = (try? database?.fetchCurrentVersionFile(idOrRootID: rawID)?.id) ?? rawID
                    let reply = try await client.send(
                        .uploadFile(
                            sourcePath: stagedURL.path,
                            parentFolderID: parentID,
                            fileName: filename,
                            replacingFileID: currentTargetID
                        )
                    ) { completed, total in
                        progressBox.value.totalUnitCount = max(1, total)
                        progressBox.value.completedUnitCount = min(completed, max(1, total))
                    }
                    if case .fileCreated(let updatedFile) = reply {
                        completionBox.value(FileProviderItem(file: updatedFile), [], false, nil)
                        return
                    }
                }

                if hasParentChange {
                    if isTargetTrash {
                        _ = try await client.send(.deleteItem(itemID: rawID, isFolder: isFolder, permanent: false))
                    } else {
                        let newParent: String?
                        if case .folder(let pid) = parentParsed { newParent = pid } else { newParent = nil }
                        if let isCurrentlyTrashed = (isFolder
                            ? (try? database?.fetchFolder(id: rawID)?.deletedAt != nil)
                            : (try? database?.fetchCurrentVersionFile(idOrRootID: rawID)?.deletedAt != nil)), isCurrentlyTrashed {
                            _ = try await client.send(.restoreItem(itemID: rawID, isFolder: isFolder))
                        }
                        _ = try await client.send(.moveItem(itemID: rawID, isFolder: isFolder, newParentID: newParent))
                    }
                }

                if hasNameChange {
                    _ = try await client.send(.renameItem(itemID: rawID, isFolder: isFolder, newName: filename))
                }

                progressBox.value.completedUnitCount = progressBox.value.totalUnitCount
                if isFolder, let updated = try? database?.fetchFolder(id: rawID) {
                    completionBox.value(FileProviderItem(folder: updated), [], false, nil)
                } else if !isFolder, let updated = try? database?.fetchCurrentVersionFile(idOrRootID: rawID) {
                    completionBox.value(FileProviderItem(file: updated), [], false, nil)
                } else {
                    completionBox.value(nil, [], false, NSFileProviderError(.noSuchItem))
                }
            } catch is CancellationError {
                completionBox.value(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            } catch {
                if case IPCError.remoteError(let msg) = error,
                   msg == L10n.tr("error.cancelled") || msg.localizedCaseInsensitiveContains("cancel") || msg.localizedCaseInsensitiveContains("отмен") {
                    completionBox.value(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
                } else {
                    completionBox.value(nil, [], false, NSFileProviderError(.serverUnreachable))
                }
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    // MARK: - Delete Item

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard let client = self.ipcClient, checkHostRunningOrDisconnect() else {
            completionHandler(NSFileProviderError(.serverUnreachable))
            return progress
        }
        let parsed = FPItemID.parse(identifier)
        let progressBox = UncheckedSendableBox(value: progress)
        let completionBox = UncheckedSendableBox(value: completionHandler)

        let task = Task {
            do {
                switch parsed {
                case .folder(let id):
                    _ = try await client.send(.deleteItem(itemID: id, isFolder: true, permanent: true))
                case .file(let id):
                    _ = try await client.send(.deleteItem(itemID: id, isFolder: false, permanent: true))
                default:
                    completionBox.value(NSFileProviderError(.noSuchItem))
                    return
                }
                progressBox.value.completedUnitCount = 1
                completionBox.value(nil)
            } catch {
                completionBox.value(NSFileProviderError(.serverUnreachable))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}

// MARK: - Cloud Thumbnails in Finder (No Full Download Required!)

extension FileProviderExtension: NSFileProviderThumbnailing {
    func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier],
        requestedSize size: CGSize,
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(max(1, itemIdentifiers.count)))
        let progressBox = UncheckedSendableBox(value: progress)
        let perItemBox = UncheckedSendableBox(value: perThumbnailCompletionHandler)
        let doneBox = UncheckedSendableBox(value: completionHandler)
        let thumbDir = self.paths.thumbnailsDirectory
        let client = self.ipcClient
        let database = self.database

        let task = Task(priority: .utility) {
            for identifier in itemIdentifiers {
                if Task.isCancelled { break }
                guard case .file(let requestedID) = FPItemID.parse(identifier) else {
                    perItemBox.value(identifier, nil, nil)
                    progressBox.value.completedUnitCount += 1
                    continue
                }
                let activeFile = try? database?.fetchCurrentVersionFile(idOrRootID: requestedID)
                let fileID = activeFile?.id ?? requestedID

                // 1. Instant hit if thumbnail already cached in shared App Group
                let safeID = SafePathValidator.safeIdentifierComponent(fileID)
                let localThumbURL = thumbDir.appendingPathComponent("\(safeID).jpg", isDirectory: false)
                if let data = try? Data(contentsOf: localThumbURL), !data.isEmpty {
                    perItemBox.value(identifier, data, nil)
                    progressBox.value.completedUnitCount += 1
                    continue
                }

                // 2. Ask Host App to fetch lightweight Telegram thumbnail on-demand (5–25 KB) for media/PDF files
                var delivered: Data? = nil
                if let client,
                   client.isHostRunning,
                   let file = activeFile,
                   !file.isEncrypted,
                   (file.isImage || file.isVideo || file.isPDF || file.resolvedUTType.conforms(to: .audio)) {
                    if let reply = try? await client.send(.fetchThumbnail(fileID: file.id)),
                       case .thumbnailReady(let path) = reply,
                       let path,
                       let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                       !data.isEmpty {
                        delivered = data
                    }
                }

                perItemBox.value(identifier, delivered, nil)
                progressBox.value.completedUnitCount += 1
            }
            doneBox.value(nil)
        }

        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}

// MARK: - Enumerator

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private let containerID: NSFileProviderItemIdentifier
    private let database: DatabaseManager

    init(containerID: NSFileProviderItemIdentifier, database: DatabaseManager) {
        self.containerID = containerID
        self.database = database
        super.init()
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        var items: [NSFileProviderItem] = []

        switch FPItemID.parse(containerID) {
        case .root:
            if let folders = try? database.listFolders(parentID: nil) {
                items.append(contentsOf: folders.map(FileProviderItem.init(folder:)))
            }
            if let files = try? database.listFiles(folderID: nil) {
                items.append(contentsOf: files.map(FileProviderItem.init(file:)))
            }
        case .folder(let folderID):
            if let folders = try? database.listFolders(parentID: folderID) {
                items.append(contentsOf: folders.map(FileProviderItem.init(folder:)))
            }
            if let files = try? database.listFiles(folderID: folderID) {
                items.append(contentsOf: files.map(FileProviderItem.init(file:)))
            }
        case .trash:
            if let folders = try? database.listTrashedFolders() {
                items.append(contentsOf: folders.map(FileProviderItem.init(folder:)))
            }
            if let files = try? database.listFiles(category: .trash, limit: 500) {
                items.append(contentsOf: files.map(FileProviderItem.init(file:)))
            }
        case .workingSet:
            let pageSize = 500
            let offset: Int
            if let token = String(data: page.rawValue, encoding: .utf8),
               token.hasPrefix("offset:"),
               let parsed = Int(token.dropFirst(7)),
               parsed >= 0 {
                offset = parsed
            } else {
                offset = 0
            }

            if offset == 0, let folders = try? database.listAllActiveFolders() {
                items.append(contentsOf: folders.map(FileProviderItem.init(folder:)))
            }
            let files = (try? database.listFiles(category: .all, limit: pageSize, offset: offset)) ?? []
            items.append(contentsOf: files.map(FileProviderItem.init(file:)))

            if !items.isEmpty {
                observer.didEnumerate(items)
            }
            if files.count == pageSize {
                let nextPage = NSFileProviderPage(Data("offset:\(offset + pageSize)".utf8))
                observer.finishEnumerating(upTo: nextPage)
            } else {
                observer.finishEnumerating(upTo: nil)
            }
            return
        default:
            break
        }

        if !items.isEmpty {
            observer.didEnumerate(items)
        }
        observer.finishEnumerating(upTo: nil)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        let seq = (try? database.currentChangeSequence()) ?? 0
        completionHandler(NSFileProviderSyncAnchor(Data("\(seq)".utf8)))
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
        let seqString = String(data: syncAnchor.rawValue, encoding: .utf8) ?? "0"
        let sinceSeq = Int64(seqString) ?? 0

        guard let batch = try? database.fetchChanges(since: sinceSeq) else {
            observer.finishEnumeratingWithError(NSFileProviderError(.cannotSynchronize))
            return
        }

        let parsedContainer = FPItemID.parse(containerID)
        var updated: [NSFileProviderItem] = []
        var deleted: [NSFileProviderItemIdentifier] = []

        for folder in batch.folders {
            let itemID = FPItemID.folder(folder.id)
            let isDeleted = (folder.deletedAt != nil)
            switch parsedContainer {
            case .workingSet:
                if isDeleted {
                    deleted.append(itemID)
                } else {
                    updated.append(FileProviderItem(folder: folder))
                }
            case .trash:
                if isDeleted {
                    updated.append(FileProviderItem(folder: folder))
                } else {
                    deleted.append(itemID)
                }
            case .root:
                if !isDeleted && folder.parentID == nil {
                    updated.append(FileProviderItem(folder: folder))
                } else {
                    deleted.append(itemID)
                }
            case .folder(let targetID):
                if !isDeleted && folder.parentID == targetID {
                    updated.append(FileProviderItem(folder: folder))
                } else {
                    deleted.append(itemID)
                }
            default:
                break
            }
        }

        for file in batch.files {
            let itemID = FPItemID.file(file.id)
            let isDeleted = (file.deletedAt != nil)
            switch parsedContainer {
            case .workingSet:
                if isDeleted {
                    deleted.append(itemID)
                } else {
                    updated.append(FileProviderItem(file: file))
                }
            case .trash:
                if isDeleted {
                    updated.append(FileProviderItem(file: file))
                } else {
                    deleted.append(itemID)
                }
            case .root:
                if !isDeleted && file.folderID == nil {
                    updated.append(FileProviderItem(file: file))
                } else {
                    deleted.append(itemID)
                }
            case .folder(let targetID):
                if !isDeleted && file.folderID == targetID {
                    updated.append(FileProviderItem(file: file))
                } else {
                    deleted.append(itemID)
                }
            default:
                break
            }
        }

        for folderID in batch.permanentlyDeletedFolderIDs {
            deleted.append(FPItemID.folder(folderID))
        }
        for fileID in batch.permanentlyDeletedFileIDs {
            deleted.append(FPItemID.file(fileID))
        }

        if !updated.isEmpty {
            observer.didUpdate(updated)
        }
        if !deleted.isEmpty {
            let uniqueDeleted = Array(Set(deleted))
            observer.didDeleteItems(withIdentifiers: uniqueDeleted)
        }

        let nextAnchor = NSFileProviderSyncAnchor(Data("\(batch.latestSeq)".utf8))
        observer.finishEnumeratingChanges(upTo: nextAnchor, moreComing: false)
    }
}
