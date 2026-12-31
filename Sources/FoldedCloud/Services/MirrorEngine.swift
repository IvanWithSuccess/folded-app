import CoreServices
import FoldedCore
import Foundation

public struct MirrorRuntimeStatus: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        case watching
        case syncing
        case paused
        case missing
        case cloudTrashed
    }

    public let state: State
    public let detail: String
    public let pendingCount: Int

    public static var paused: MirrorRuntimeStatus { MirrorRuntimeStatus(state: .paused, detail: L10n.tr("mirror.status.paused"), pendingCount: 0) }
    public static var missing: MirrorRuntimeStatus { MirrorRuntimeStatus(state: .missing, detail: L10n.tr("mirror.status.missing"), pendingCount: 0) }
    public static var cloudTrashed: MirrorRuntimeStatus { MirrorRuntimeStatus(state: .cloudTrashed, detail: L10n.tr("mirror.status.cloudTrashed"), pendingCount: 0) }
}

public actor MirrorEngine {
    /// Uploads a local file into the mirror's cloud folder subtree, returning the saved `FileRecord` if successful.
    public typealias SyncFileHandler = @Sendable (_ localURL: URL, _ rule: MirrorRuleRecord, _ relativeSubpath: String) async -> FileRecord?
    /// Extended upload handler that receives a precomputed SHA-256 to eliminate double disk hashing.
    public typealias SyncFileWithHashHandler = @Sendable (_ localURL: URL, _ rule: MirrorRuleRecord, _ relativeSubpath: String, _ precomputedSHA256: String?) async -> FileRecord?
    /// Downloads a cloud `FileRecord` directly to `destinationURL`, returning `true` on success.
    public typealias DownloadFileHandler = @Sendable (_ file: FileRecord, _ destinationURL: URL) async -> Bool

    private struct LocalFingerprint: Equatable, Sendable {
        let size: Int64
        let modifiedTime: TimeInterval

        func matchesPersisted(_ saved: MirrorFileStateRecord?) -> Bool {
            guard let saved,
                  let savedSize = saved.lastLocalSize,
                  let savedMtime = saved.lastLocalMtime else {
                return false
            }
            return savedSize == size && abs(savedMtime - modifiedTime) < 0.001
        }
    }

    private struct FSEventItem: Sendable {
        let path: String
        let flags: FSEventStreamEventFlags
    }

    private final class StreamBox: @unchecked Sendable {
        let rule: MirrorRuleRecord
        let onEvents: @Sendable ([FSEventItem]) -> Void
        var stream: FSEventStreamRef?

        init(rule: MirrorRuleRecord, onEvents: @escaping @Sendable ([FSEventItem]) -> Void) {
            self.rule = rule
            self.onEvents = onEvents
        }

        func start() {
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )

            let pathsToWatch = [rule.localPath] as CFArray
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagNoDefer
                    | kFSEventStreamCreateFlagIgnoreSelf
            )

            let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, _ in
                guard let info = clientCallBackInfo, numEvents > 0 else { return }
                let box = Unmanaged<StreamBox>.fromOpaque(info).takeUnretainedValue()
                let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
                let count = min(numEvents, paths.count)
                var items: [FSEventItem] = []
                items.reserveCapacity(count)
                for i in 0..<count {
                    items.append(FSEventItem(path: paths[i], flags: eventFlags[i]))
                }
                if !items.isEmpty {
                    box.onEvents(items)
                }
            }

            if let stream = FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &context,
                pathsToWatch,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                1.0,
                flags
            ) {
                self.stream = stream
                FSEventStreamSetDispatchQueue(stream, DispatchQueue.global(qos: .utility))
                FSEventStreamStart(stream)
            }
        }

        func stop() {
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
                self.stream = nil
            }
        }
    }

    private let database: DatabaseManager
    private let syncFileWithHashHandler: SyncFileWithHashHandler
    private let downloadFileHandler: DownloadFileHandler?
    private let maxConcurrentSyncFiles: Int = 3
    private var activeStreams: [String: StreamBox] = [:]
    private var debounceTasks: [String: Task<Void, Never>] = [:]
    private var scanTasks: [String: Task<Void, Never>] = [:]
    private var activeStatuses: [String: MirrorRuntimeStatus] = [:]
    private var inFlightPaths: Set<String> = []
    private var lastSyncedFingerprints: [String: LocalFingerprint] = [:]
    private var suppressedCanonicalPaths: [String: Date] = [:]
    private var statusObserver: (@Sendable () async -> Void)?
    private var lastStatusNotifyAt: CFAbsoluteTime = 0

    public init(
        database: DatabaseManager,
        syncFileHandler: @escaping SyncFileHandler,
        downloadFileHandler: DownloadFileHandler? = nil
    ) {
        self.database = database
        self.syncFileWithHashHandler = { localURL, rule, relativeSubpath, _ in
            await syncFileHandler(localURL, rule, relativeSubpath)
        }
        self.downloadFileHandler = downloadFileHandler
    }

    public init(
        database: DatabaseManager,
        syncFileWithHashHandler: @escaping SyncFileWithHashHandler,
        downloadFileHandler: DownloadFileHandler? = nil
    ) {
        self.database = database
        self.syncFileWithHashHandler = syncFileWithHashHandler
        self.downloadFileHandler = downloadFileHandler
    }

    public func setStatusObserver(_ observer: @escaping @Sendable () async -> Void) {
        self.statusObserver = observer
    }

    public func startAll(triggerInitialScans: Bool = true) {
        stopAll()
        guard let rules = try? database.listMirrorRules() else { return }
        for rule in rules where rule.enabled {
            startWatching(rule: rule)
            if triggerInitialScans {
                triggerInitialScan(for: rule)
            }
        }
    }

    public func stopAll() {
        for (_, task) in scanTasks { task.cancel() }
        scanTasks.removeAll()
        for (_, task) in debounceTasks { task.cancel() }
        debounceTasks.removeAll()
        for (_, box) in activeStreams { box.stop() }
        activeStreams.removeAll()
        activeStatuses.removeAll()
        inFlightPaths.removeAll()
        suppressedCanonicalPaths.removeAll()
    }

    public func startWatching(rule: MirrorRuleRecord) {
        stopWatching(ruleID: rule.id)
        guard rule.enabled else {
            activeStatuses[rule.id] = .paused
            return
        }
        guard FileManager.default.fileExists(atPath: rule.localPath),
              !SafePathValidator.isSymbolicLink(atPath: rule.localPath) else {
            activeStatuses[rule.id] = .missing
            notifyStatusChanged()
            return
        }
        if isCloudFolderTrashedOrMissing(folderID: rule.remoteFolderID) {
            activeStatuses[rule.id] = .cloudTrashed
            notifyStatusChanged()
            return
        }

        let box = StreamBox(rule: rule) { [weak self] events in
            guard let self else { return }
            Task {
                await self.handleFSEvents(events, for: rule)
            }
        }
        box.start()
        activeStreams[rule.id] = box
        activeStatuses[rule.id] = MirrorRuntimeStatus(state: .watching, detail: L10n.tr("mirror.status.watching"), pendingCount: 0)
        notifyStatusChanged()
    }

    /// Re-evaluates all configured mirror rules after a cloud folder was trashed, restored, or permanently deleted.
    /// Immediately pauses mirrors pointing to a trashed cloud folder (so edits never upload silently into Trash),
    /// stops orphaned FSEvents streams for permanently deleted folders, and resumes restored mirrors automatically.
    public func syncWithCloudFolderStates() {
        let rules = (try? database.listMirrorRules()) ?? []
        let validRuleIDs = Set(rules.map(\.id))

        // Stop any FSEvents stream whose mirror_rule was cascade-deleted when Trash was emptied
        for activeID in Array(activeStreams.keys) where !validRuleIDs.contains(activeID) {
            stopWatching(ruleID: activeID)
            activeStatuses.removeValue(forKey: activeID)
        }

        for rule in rules {
            if !rule.enabled {
                if activeStreams[rule.id] != nil { stopWatching(ruleID: rule.id) }
                activeStatuses[rule.id] = .paused
            } else if !FileManager.default.fileExists(atPath: rule.localPath) {
                if activeStreams[rule.id] != nil { stopWatching(ruleID: rule.id) }
                activeStatuses[rule.id] = .missing
            } else if isCloudFolderTrashedOrMissing(folderID: rule.remoteFolderID) {
                if activeStreams[rule.id] != nil { stopWatching(ruleID: rule.id) }
                activeStatuses[rule.id] = .cloudTrashed
            } else if activeStreams[rule.id] == nil {
                startWatching(rule: rule)
            }
        }
        notifyStatusChanged()
    }

    private func isCloudFolderTrashedOrMissing(folderID: String) -> Bool {
        guard let folder = try? database.fetchFolder(id: folderID) else { return true }
        return folder.deletedAt != nil
    }

    public func stopWatching(ruleID: String) {
        scanTasks[ruleID]?.cancel()
        scanTasks.removeValue(forKey: ruleID)

        let prefix = "\(ruleID)::"
        for (key, task) in debounceTasks where key.hasPrefix(prefix) {
            task.cancel()
            debounceTasks.removeValue(forKey: key)
        }

        activeStreams[ruleID]?.stop()
        activeStreams.removeValue(forKey: ruleID)
        activeStatuses[ruleID] = .paused
        notifyStatusChanged()
    }

    public func runtimeStatus(for ruleID: String) -> MirrorRuntimeStatus {
        activeStatuses[ruleID] ?? .paused
    }

    public func status(for ruleID: String) -> String {
        runtimeStatus(for: ruleID).detail
    }

    /// Runs a full non-destructive 3-way reconciliation for `rule`:
    /// - Uploads new/modified local files
    /// - In `.twoWay` mode, downloads new/modified cloud files (with zero echo-loop and zero-loss conflict copies)
    /// - NEVER propagates deletions (additive non-destructive sync policy)
    public func triggerInitialScan(for rule: MirrorRuleRecord) {
        guard FileManager.default.fileExists(atPath: rule.localPath),
              !SafePathValidator.isSymbolicLink(atPath: rule.localPath) else {
            activeStatuses[rule.id] = .missing
            notifyStatusChanged()
            return
        }

        scanTasks[rule.id]?.cancel()
        scanTasks[rule.id] = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.reconcileRule(rule)
            await self.clearScanTask(ruleID: rule.id)
        }
    }

    /// Awaits full non-destructive 3-way reconciliation for `rule` directly (useful for tests & explicit sync).
    public func reconcileRule(_ rule: MirrorRuleRecord) async {
        guard FileManager.default.fileExists(atPath: rule.localPath),
              !SafePathValidator.isSymbolicLink(atPath: rule.localPath) else {
            setStatus(ruleID: rule.id, .missing, force: true)
            return
        }
        guard !isCloudFolderTrashedOrMissing(folderID: rule.remoteFolderID) else {
            if activeStreams[rule.id] != nil {
                stopWatching(ruleID: rule.id)
            }
            setStatus(ruleID: rule.id, .cloudTrashed, force: true)
            return
        }

        let rootURL = URL(fileURLWithPath: rule.localPath)
        let rootPath = rule.localPath
        let patterns = rule.parsedIgnorePatterns
        let db = self.database
        let cachedFingerprints = self.lastSyncedFingerprints

        // 1. Offload directory enumeration, SQLite subtree load, and stat() fast-path filtering
        //    to a utility background thread (Apple Silicon E-cores) so neither UI nor MirrorEngine actor blocks!
        struct PendingWorkItem: Sendable {
            let relPath: String
            let localURL: URL?
            let localFP: LocalFingerprint?
            let cloudEntry: DatabaseManager.SubtreeFileEntry?
            let savedState: MirrorFileStateRecord?
        }

        let scanPlan = await Task.detached(priority: .utility) { () -> (totalCount: Int, pending: [PendingWorkItem], refreshedFingerprints: [String: LocalFingerprint]) in
            let localURLs = Self.collectRegularFiles(under: rootURL)
                .filter { !Self.shouldIgnorePath($0.path, patterns: patterns) }
            // Key by case-folded path (`lowercased()`) so macOS case-insensitive APFS never treats
            // `Report.pdf` (local) and `report.pdf` (cloud) as two separate colliding paths!
            var localByFoldedKey: [String: (relPath: String, url: URL)] = [:]
            localByFoldedKey.reserveCapacity(localURLs.count)
            for url in localURLs {
                let rel = Self.computeRelativeSubpath(of: url.path, root: rootPath)
                localByFoldedKey[rel.lowercased()] = (rel, url)
            }

            var cloudByFoldedKey: [String: DatabaseManager.SubtreeFileEntry] = [:]
            if let cloudEntries = try? db.listSubtreeFiles(inFolderID: rule.remoteFolderID) {
                cloudByFoldedKey.reserveCapacity(cloudEntries.count)
                for entry in cloudEntries where !Self.shouldIgnorePath(entry.relPath, patterns: patterns) {
                    let k = entry.relPath.lowercased()
                    if let prev = cloudByFoldedKey[k], prev.file.updatedAt > entry.file.updatedAt {
                        continue
                    }
                    cloudByFoldedKey[k] = entry
                }
            }

            var savedStatesByFoldedKey: [String: MirrorFileStateRecord] = [:]
            if let states = try? db.listMirrorFileStates(ruleID: rule.id) {
                savedStatesByFoldedKey.reserveCapacity(states.count)
                for st in states {
                    savedStatesByFoldedKey[st.relPath.lowercased()] = st
                }
            }

            let allFoldedKeys = Set(localByFoldedKey.keys).union(cloudByFoldedKey.keys).sorted()
            var pending: [PendingWorkItem] = []
            var refreshedFPs: [String: LocalFingerprint] = [:]

            for foldedKey in allFoldedKeys {
                if Task.isCancelled { break }
                let localPair = localByFoldedKey[foldedKey]
                let localURL = localPair?.url
                let cloudEntry = cloudByFoldedKey[foldedKey]
                let relPath = localPair?.relPath ?? cloudEntry?.relPath ?? foldedKey
                let savedState = savedStatesByFoldedKey[foldedKey]

                if let localURL, let cloudFile = cloudEntry?.file,
                   let fp = Self.readFingerprint(atPath: localURL.path) {
                    let key = "\(rule.id)::\(Self.canonicalPath(localURL.path))"
                    let cloudUnchanged = savedState?.lastFileID == cloudFile.id
                        && (cloudFile.sha256 == nil || savedState?.lastSHA256 == cloudFile.sha256)
                    if cloudUnchanged && (cachedFingerprints[key] == fp || fp.matchesPersisted(savedState)) {
                        refreshedFPs[key] = fp
                        continue
                    }
                    pending.append(PendingWorkItem(
                        relPath: relPath,
                        localURL: localURL,
                        localFP: fp,
                        cloudEntry: cloudEntry,
                        savedState: savedState
                    ))
                } else {
                    let fp = localURL.flatMap { Self.readFingerprint(atPath: $0.path) }
                    pending.append(PendingWorkItem(
                        relPath: relPath,
                        localURL: localURL,
                        localFP: fp,
                        cloudEntry: cloudEntry,
                        savedState: savedState
                    ))
                }
            }
            return (allFoldedKeys.count, pending, refreshedFPs)
        }.value

        for (k, v) in scanPlan.refreshedFingerprints {
            lastSyncedFingerprints[k] = v
        }

        if scanPlan.pending.isEmpty {
            if !Task.isCancelled {
                try? database.updateMirrorSyncTimestamp(id: rule.id)
                let finalState: MirrorRuntimeStatus = isWatching(ruleID: rule.id)
                    ? MirrorRuntimeStatus(state: .watching, detail: L10n.tr("mirror.status.watching"), pendingCount: 0)
                    : .paused
                setStatus(ruleID: rule.id, finalState, force: true)
            }
            return
        }

        setStatus(
            ruleID: rule.id,
            MirrorRuntimeStatus(
                state: .syncing,
                detail: L10n.tr("mirror.status.checkingFiles", Int64(scanPlan.pending.count)),
                pendingCount: scanPlan.pending.count
            ),
            force: true
        )

        // 2. Process changed/new files with bounded concurrency (keeps Telegram upload pipe full without spiking CPU!)
        let totalPending = scanPlan.pending.count
        var remaining = totalPending
        let concurrency = max(1, min(maxConcurrentSyncFiles, totalPending))

        await withTaskGroup(of: Void.self) { group in
            var nextIdx = 0

            func enqueueNext() {
                guard !Task.isCancelled, nextIdx < totalPending else { return }
                let item = scanPlan.pending[nextIdx]
                nextIdx += 1
                group.addTask(priority: .utility) { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    await self.reconcileSinglePath(
                        relPath: item.relPath,
                        localURL: item.localURL,
                        localFP: item.localFP,
                        cloudEntry: item.cloudEntry,
                        savedState: item.savedState,
                        rule: rule
                    )
                }
            }

            for _ in 0..<concurrency {
                enqueueNext()
            }
            while await group.next() != nil {
                remaining -= 1
                if remaining > 0 {
                    setStatus(
                        ruleID: rule.id,
                        MirrorRuntimeStatus(
                            state: .syncing,
                            detail: L10n.tr("mirror.status.syncingRemaining", Int64(remaining)),
                            pendingCount: remaining
                        ),
                        force: false
                    )
                }
                enqueueNext()
            }
        }

        if !Task.isCancelled {
            try? database.updateMirrorSyncTimestamp(id: rule.id)
            let finalState: MirrorRuntimeStatus = isWatching(ruleID: rule.id)
                ? MirrorRuntimeStatus(state: .watching, detail: L10n.tr("mirror.status.watching"), pendingCount: 0)
                : .paused
            setStatus(ruleID: rule.id, finalState, force: true)
        }
    }

    /// Reconciles all enabled two-way mirrors against the latest cloud metadata (e.g. after pulling a manifest from another Mac).
    public func pullCloudUpdatesForAllTwoWayMirrors() async {
        guard let rules = try? database.listMirrorRules() else { return }
        for rule in rules where rule.enabled && rule.syncMode == .twoWay {
            guard scanTasks[rule.id] == nil else { continue }
            await reconcileRule(rule)
        }
    }

    /// Immediately writes a restored historical version into any active two-way mirror containing `file`.
    public func applyRestoredVersionToMirrors(file: FileRecord) async {
        guard let downloadFileHandler,
              let rules = try? database.listMirrorRules() else { return }
        for rule in rules where rule.enabled && rule.syncMode == .twoWay {
            guard let relPath = try? database.relativePath(of: file, insideFolderID: rule.remoteFolderID),
                  let targetURL = SafePathValidator.safeChildURL(root: URL(fileURLWithPath: rule.localPath), relativePath: relPath) else {
                continue
            }
            _ = await downloadCloudFileToLocal(file: file, targetURL: targetURL, relPath: relPath, rule: rule, handler: downloadFileHandler)
        }
    }

    private func reconcileSinglePath(
        relPath: String,
        localURL: URL?,
        localFP: LocalFingerprint?,
        cloudEntry: DatabaseManager.SubtreeFileEntry?,
        savedState: MirrorFileStateRecord?,
        rule: MirrorRuleRecord
    ) async {
        let rootURL = URL(fileURLWithPath: rule.localPath)
        guard let targetURL = localURL ?? SafePathValidator.safeChildURL(root: rootURL, relativePath: relPath) else {
            // Reject any tampered/malicious relative path attempting traversal (`..`, absolute, or symlink escape)
            return
        }
        guard !SafePathValidator.isSymbolicLink(atPath: targetURL.path) else {
            return
        }
        let key = "\(rule.id)::\(Self.canonicalPath(targetURL.path))"
        guard !inFlightPaths.contains(key) else { return }

        // Fast-path skip when file exists locally, cloud matches stored state, and local fingerprint is unchanged
        let effectiveState = savedState ?? (try? database.fetchMirrorFileState(ruleID: rule.id, relPath: relPath))
        let effectiveFP = localFP ?? localURL.flatMap { Self.readFingerprint(atPath: $0.path) }
        if localURL != nil,
           let cloudFile = cloudEntry?.file,
           let fp = effectiveFP,
           (lastSyncedFingerprints[key] == fp || fp.matchesPersisted(effectiveState)),
           effectiveState?.lastFileID == cloudFile.id,
           (cloudFile.sha256 == nil || effectiveState?.lastSHA256 == cloudFile.sha256) {
            lastSyncedFingerprints[key] = fp
            return
        }

        inFlightPaths.insert(key)
        defer { inFlightPaths.remove(key) }

        // Offload SHA-256 disk read to a background utility thread (Apple Silicon E-cores) so MirrorEngine stays responsive!
        let localSHA: String?
        if let localURL {
            localSHA = await Task.detached(priority: .utility) {
                try? StreamChunker.computeSHA256(of: localURL)
            }.value
        } else {
            localSHA = nil
        }

        let action = MirrorReconciler.decide(
            syncMode: rule.syncMode,
            localSHA: localSHA,
            cloudExists: cloudEntry != nil,
            cloudSHA: cloudEntry?.file.sha256,
            lastSyncedSHA: effectiveState?.lastSHA256
        )

        switch action {
        case .inSync:
            let fp = localURL.flatMap { Self.readFingerprint(atPath: $0.path) } ?? effectiveFP
            if let fp {
                lastSyncedFingerprints[key] = fp
            }
            if let sha = localSHA ?? cloudEntry?.file.sha256 {
                try? database.upsertMirrorFileState(MirrorFileStateRecord(
                    ruleID: rule.id,
                    relPath: relPath,
                    lastSHA256: sha,
                    lastFileID: cloudEntry?.file.id,
                    lastLocalSize: fp?.size,
                    lastLocalMtime: fp?.modifiedTime
                ))
            }

        case .uploadLocal:
            guard let localURL else { return }
            let uploaded = await syncFileWithHashHandler(localURL, rule, relPath, localSHA)
            let fp = Self.readFingerprint(atPath: localURL.path) ?? effectiveFP
            if let fp {
                lastSyncedFingerprints[key] = fp
            }
            if let sha = uploaded?.sha256 ?? localSHA {
                try? database.upsertMirrorFileState(MirrorFileStateRecord(
                    ruleID: rule.id,
                    relPath: relPath,
                    lastSHA256: sha,
                    lastFileID: uploaded?.id ?? cloudEntry?.file.id,
                    lastLocalSize: fp?.size,
                    lastLocalMtime: fp?.modifiedTime
                ))
            }

        case .downloadCloud:
            guard let cloudFile = cloudEntry?.file, let downloadFileHandler else { return }
            _ = await downloadCloudFileToLocal(
                file: cloudFile,
                targetURL: targetURL,
                relPath: relPath,
                rule: rule,
                handler: downloadFileHandler
            )

        case .conflictKeepBothDownloadCloud:
            guard let localURL, let cloudFile = cloudEntry?.file, let downloadFileHandler else { return }
            let rootURL = URL(fileURLWithPath: rule.localPath)
            guard let safeTarget = SafePathValidator.safeChildURL(root: rootURL, relativePath: relPath),
                  !SafePathValidator.isSymbolicLink(atPath: safeTarget.path) else {
                return
            }

            // 1. Download & verify/decrypt the cloud version into a temporary staging file FIRST!
            //    If Mac #2 is offline or hasn't imported the E2EE Recovery Key yet, abort cleanly
            //    BEFORE creating/uploading any conflict copy (prevents 60s conflict-file spam loops!).
            let safeTempName = SafePathValidator.sanitizeFileName(safeTarget.lastPathComponent)
            let tempDest = FileManager.default.temporaryDirectory
                .appendingPathComponent("folded-mirror-dl-\(UUID().uuidString)-\(safeTempName)")
            defer { try? FileManager.default.removeItem(at: tempDest) }

            guard await downloadFileHandler(cloudFile, tempDest),
                  FileManager.default.fileExists(atPath: tempDest.path) else {
                return
            }

            // 2. Preserve local edits as a sibling conflict file so ZERO bytes are ever lost!
            let conflictName = MirrorReconciler.makeConflictFileName(originalName: SafePathValidator.sanitizeFileName(localURL.lastPathComponent))
            let conflictURL = localURL.deletingLastPathComponent().appendingPathComponent(conflictName)
            let conflictRelPath = relativeSubpath(of: conflictURL.path, root: rule.localPath)
            do {
                suppressEvents(forPath: conflictURL.path)
                try FileManager.default.copyItem(at: localURL, to: conflictURL)
                if let conflictUploaded = await syncFileWithHashHandler(conflictURL, rule, conflictRelPath, localSHA) {
                    let cKey = "\(rule.id)::\(Self.canonicalPath(conflictURL.path))"
                    let cFP = Self.readFingerprint(atPath: conflictURL.path)
                    if let cFP {
                        lastSyncedFingerprints[cKey] = cFP
                    }
                    try? database.upsertMirrorFileState(MirrorFileStateRecord(
                        ruleID: rule.id,
                        relPath: conflictRelPath,
                        lastSHA256: conflictUploaded.sha256 ?? localSHA,
                        lastFileID: conflictUploaded.id,
                        lastLocalSize: cFP?.size,
                        lastLocalMtime: cFP?.modifiedTime
                    ))
                }
            } catch {
                // If conflict copy fails, abort overwriting local file to guarantee zero data loss!
                return
            }

            // 3. Atomically swap the already-verified downloaded cloud version into the canonical path
            _ = await commitDownloadedTempFileToLocal(
                file: cloudFile,
                tempDest: tempDest,
                safeTarget: safeTarget,
                relPath: relPath,
                rule: rule
            )
        }
    }

    private func downloadCloudFileToLocal(
        file: FileRecord,
        targetURL: URL,
        relPath: String,
        rule: MirrorRuleRecord,
        handler: DownloadFileHandler
    ) async -> Bool {
        // Final containment & symlink guard right before touching the filesystem
        let rootURL = URL(fileURLWithPath: rule.localPath)
        guard let safeTarget = SafePathValidator.safeChildURL(root: rootURL, relativePath: relPath),
              !SafePathValidator.isSymbolicLink(atPath: safeTarget.path) else {
            return false
        }

        let parentDir = safeTarget.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let safeTempName = SafePathValidator.sanitizeFileName(safeTarget.lastPathComponent)
        let tempDest = FileManager.default.temporaryDirectory
            .appendingPathComponent("folded-mirror-dl-\(UUID().uuidString)-\(safeTempName)")
        defer { try? FileManager.default.removeItem(at: tempDest) }

        guard await handler(file, tempDest),
              FileManager.default.fileExists(atPath: tempDest.path) else {
            return false
        }

        return await commitDownloadedTempFileToLocal(
            file: file,
            tempDest: tempDest,
            safeTarget: safeTarget,
            relPath: relPath,
            rule: rule
        )
    }

    private func commitDownloadedTempFileToLocal(
        file: FileRecord,
        tempDest: URL,
        safeTarget: URL,
        relPath: String,
        rule: MirrorRuleRecord
    ) async -> Bool {
        let parentDir = safeTarget.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        // Suppress FSEvents BEFORE touching the watched folder so our own write never echoes back!
        suppressEvents(forPath: safeTarget.path)
        do {
            if FileManager.default.fileExists(atPath: safeTarget.path) {
                guard !SafePathValidator.isSymbolicLink(atPath: safeTarget.path) else { return false }
                _ = try FileManager.default.replaceItemAt(safeTarget, withItemAt: tempDest)
            } else {
                try FileManager.default.moveItem(at: tempDest, to: safeTarget)
            }
        } catch {
            return false
        }

        let key = "\(rule.id)::\(Self.canonicalPath(safeTarget.path))"
        let fp = Self.readFingerprint(atPath: safeTarget.path)
        if let fp {
            lastSyncedFingerprints[key] = fp
        }
        let downloadedSHA: String?
        if let knownSHA = file.sha256 {
            downloadedSHA = knownSHA
        } else {
            downloadedSHA = await Task.detached(priority: .utility) {
                try? StreamChunker.computeSHA256(of: safeTarget)
            }.value
        }
        try? database.upsertMirrorFileState(MirrorFileStateRecord(
            ruleID: rule.id,
            relPath: relPath,
            lastSHA256: downloadedSHA,
            lastFileID: file.id,
            lastLocalSize: fp?.size,
            lastLocalMtime: fp?.modifiedTime
        ))
        return true
    }

    private func suppressEvents(forPath path: String) {
        let canonical = Self.canonicalPath(path)
        suppressedCanonicalPaths[canonical] = Date().addingTimeInterval(4.0)
    }

    private func isSuppressed(path: String) -> Bool {
        let canonical = Self.canonicalPath(path)
        guard let expiry = suppressedCanonicalPaths[canonical] else { return false }
        if Date() < expiry {
            return true
        }
        suppressedCanonicalPaths.removeValue(forKey: canonical)
        return false
    }

    private func isWatching(ruleID: String) -> Bool {
        activeStreams[ruleID] != nil
    }

    private func clearScanTask(ruleID: String) {
        scanTasks.removeValue(forKey: ruleID)
    }

    private func setStatus(ruleID: String, _ status: MirrorRuntimeStatus, force: Bool = true) {
        activeStatuses[ruleID] = status
        notifyStatusChanged(force: force)
    }

    private func notifyStatusChanged(force: Bool = true) {
        guard let obs = statusObserver else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastStatusNotifyAt) < 0.4 {
            return
        }
        lastStatusNotifyAt = now
        Task(priority: .utility) { await obs() }
    }

    private static func collectRegularFiles(under rootURL: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        var urls: [URL] = []
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true else { continue }
            urls.append(url)
        }
        return urls
    }

    /// Strictly filters FSEvents so Finder/Spotlight/QuickLook metadata touches & deletions NEVER trigger sync!
    /// (Non-destructive sync: local deletions are strictly ignored.)
    private static func isContentModificationEvent(_ flags: FSEventStreamEventFlags) -> Bool {
        let contentMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemCreated
                | kFSEventStreamEventFlagItemModified
                | kFSEventStreamEventFlagItemRenamed
        )
        let isDirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
        let removedFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved)

        if (flags & isDirFlag) != 0 { return false }
        if (flags & removedFlag) != 0 && (flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated)) == 0 {
            return false
        }
        return (flags & contentMask) != 0
    }

    private func handleFSEvents(_ events: [FSEventItem], for rule: MirrorRuleRecord) {
        let patterns = rule.parsedIgnorePatterns
        for event in events {
            guard Self.isContentModificationEvent(event.flags) else { continue }
            let path = event.path
            guard !shouldIgnore(path: path, patterns: patterns) else { continue }
            guard !isSuppressed(path: path) else { continue }

            // Never follow or upload symbolic links planted inside a mirrored folder!
            guard !SafePathValidator.isSymbolicLink(atPath: path) else { continue }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
                continue
            }

            let canonical = Self.canonicalPath(path)
            let key = "\(rule.id)::\(canonical)"
            if let fp = Self.readFingerprint(atPath: path), lastSyncedFingerprints[key] == fp {
                continue
            }

            debounceTasks[key]?.cancel()
            debounceTasks[key] = Task(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self else { return }
                await self.syncPathIfNeeded(path, rule: rule)
                try? self.database.updateMirrorSyncTimestamp(id: rule.id)
                await self.clearDebounce(key: key)
            }
        }
    }

    private func syncPathIfNeeded(_ path: String, rule: MirrorRuleRecord) async {
        guard !isSuppressed(path: path) else { return }
        // Block symlink exfiltration: never read/upload a symlink or a file outside the mirror root
        guard !SafePathValidator.isSymbolicLink(atPath: path) else { return }
        let rootPrefix = Self.canonicalPath(rule.localPath).hasSuffix("/")
            ? Self.canonicalPath(rule.localPath)
            : Self.canonicalPath(rule.localPath) + "/"
        guard Self.canonicalPath(path).hasPrefix(rootPrefix) else { return }
        if isCloudFolderTrashedOrMissing(folderID: rule.remoteFolderID) {
            stopWatching(ruleID: rule.id)
            setStatus(ruleID: rule.id, .cloudTrashed)
            return
        }
        let canonical = Self.canonicalPath(path)
        let key = "\(rule.id)::\(canonical)"
        guard !inFlightPaths.contains(key) else { return }

        guard let fp = Self.readFingerprint(atPath: path) else { return }
        if lastSyncedFingerprints[key] == fp {
            return
        }

        inFlightPaths.insert(key)
        defer { inFlightPaths.remove(key) }

        let url = URL(fileURLWithPath: path)
        let rel = relativeSubpath(of: path, root: rule.localPath)
        let localSHA = await Task.detached(priority: .utility) {
            try? StreamChunker.computeSHA256(of: url)
        }.value
        let uploaded = await syncFileWithHashHandler(url, rule, rel, localSHA)

        let finalFP = Self.readFingerprint(atPath: path) ?? fp
        lastSyncedFingerprints[key] = finalFP

        if let sha = uploaded?.sha256 ?? localSHA {
            try? database.upsertMirrorFileState(MirrorFileStateRecord(
                ruleID: rule.id,
                relPath: rel,
                lastSHA256: sha,
                lastFileID: uploaded?.id,
                lastLocalSize: finalFP.size,
                lastLocalMtime: finalFP.modifiedTime
            ))
        }
    }

    private static func readFingerprint(atPath path: String) -> LocalFingerprint? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let modDate = attrs[.modificationDate] as? Date else {
            return nil
        }
        return LocalFingerprint(size: size, modifiedTime: modDate.timeIntervalSince1970)
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func clearDebounce(key: String) {
        debounceTasks.removeValue(forKey: key)
    }

    private nonisolated func relativeSubpath(of fullPath: String, root: String) -> String {
        Self.computeRelativeSubpath(of: fullPath, root: root)
    }

    private static func computeRelativeSubpath(of fullPath: String, root: String) -> String {
        let resolvedFull = Self.canonicalPath(fullPath)
        let resolvedRoot = Self.canonicalPath(root)
        let normalizedRoot = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        if resolvedFull.hasPrefix(normalizedRoot) {
            return String(resolvedFull.dropFirst(normalizedRoot.count))
        }
        return URL(fileURLWithPath: resolvedFull).lastPathComponent
    }

    private nonisolated func shouldIgnore(path: String, patterns: [String]) -> Bool {
        Self.shouldIgnorePath(path, patterns: patterns)
    }

    private static func shouldIgnorePath(_ path: String, patterns: [String]) -> Bool {
        let url = URL(fileURLWithPath: path)
        let components = url.pathComponents
        let fileName = url.lastPathComponent
        if fileName.hasPrefix("._") || fileName == ".DS_Store" || fileName.hasSuffix(".crdownload") || fileName.hasSuffix(".download") {
            return true
        }
        for pattern in patterns {
            if pattern.hasPrefix("*.") {
                let suffix = String(pattern.dropFirst(1))
                if fileName.hasSuffix(suffix) { return true }
            } else if components.contains(pattern) || fileName == pattern {
                return true
            }
        }
        return false
    }
}
