import AppKit
import CryptoKit
import FoldedCore
import Foundation
import Observation
import ServiceManagement
import UniformTypeIdentifiers
@preconcurrency import UserNotifications

public enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case general
    case storage
    case mirrors
    case security

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: return L10n.tr("tab.general")
        case .storage: return L10n.tr("tab.storage")
        case .mirrors: return L10n.tr("tab.mirrors")
        case .security: return L10n.tr("tab.security")
        }
    }

    public var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .storage: return "internaldrive"
        case .mirrors: return "folder.badge.gearshape"
        case .security: return "lock.shield"
        }
    }
}

@MainActor
@Observable
public final class AppModel {
    // Core services (zero standalone file-browser or streaming bloat)
    public let paths: AppPaths
    public let config: AppConfiguration
    public let database: DatabaseManager
    public let keychain: KeychainVault
    public let tdlib: TDLibService
    public let cacheManager: CacheManager
    public let spotlight: SpotlightIndexer
    public let ocrEngine: OCREngine
    public let registrar: FileProviderRegistrar
    public let transferEngine: TransferEngine
    public let manifestSync: ManifestSyncService
    public let maintenanceEngine: CloudMaintenanceEngine
    public let updater: AppUpdaterService
    public var mirrorEngine: MirrorEngine!
    private var ipcServer: AppGroupIPCServer?
    private var hasBootstrapped: Bool = false

    // Auth & Onboarding
    public var authState: TelegramAuthState = .idle
    public var userProfile: TelegramUserProfile?
    public var storageChatID: Int64 = 0
    public var hasSavedSession: Bool = false
    public var needsOnboarding: Bool = false
    public var isPreparingWorkspace: Bool = false
    public var isLoadingChannels: Bool = false
    public var availableChannels: [TelegramChannelInfo] = []
    public var storageHubHealth: StorageHubHealth = .unknown
    public var isE2EEEnabled: Bool = false
    public var isManifestEncryptionEnabled: Bool = false
    public var manifestRequiresRecoveryKey: Bool = false
    public var lastGeneratedRecoveryKey: String?

    // Preferences, Help & Updates
    public var selectedSettingsTab: SettingsTab = .general
    public var showHelpSheet: Bool = false
    public var showUpdateSheet: Bool = false
    public var updateState: AppUpdateState = .idle
    public var autoCheckUpdates: Bool = true
    public var autoInstallUpdates: Bool = false
    private var mainWindowOpener: (() -> Void)? = nil

    public static let openMainWindowNotification = Notification.Name("com.folded.cloud.openMainWindow")

    public func registerMainWindowOpener(_ opener: @escaping () -> Void) {
        self.mainWindowOpener = opener
    }

    // Live Transfers & Mirrors
    public var transfers: [TransferItemSnapshot] = []
    public var mirrorRules: [MirrorRuleRecord] = []
    public var mirrorRuntimeStatuses: [String: MirrorRuntimeStatus] = [:]
    public var mirrorFolderStats: [String: DatabaseManager.FolderStats] = [:]
    public var mirrorCloudDisplayNames: [String: String] = [:]

    // Settings & Telemetry
    public var maxConcurrentChunks: Int = 3
    public var maxCacheGB: Double = 10.0
    public var customChunkLimitGB: Double = 1.9
    public var autostartEnabled: Bool = false
    public var autostartRequiresApproval: Bool = false
    public var fileProviderStatus: FileProviderStatus = .notRegistered
    public var fileProviderRegistered: Bool { fileProviderStatus == .enabled }
    public var storageStats: StorageStats = StorageStats(totalFiles: 0, totalFolders: 0, totalCloudBytes: 0, cachedFiles: 0, cachedBytes: 0)
    public var storageFormatAudit: StorageFormatAudit = .empty
    public var maintenanceSnapshot: MaintenanceProgressSnapshot? = nil
    public var isRebuildingManifest: Bool = false
    public var isSyncingManifest: Bool = false

    public var isMaintenanceActive: Bool {
        maintenanceSnapshot?.isRunningOrWaiting == true
    }

    public var currentTargetChunkBytes: Int64 {
        ChunkConstants.maxChunkSize(isPremium: userProfile?.isPremium == true, customLimitGB: customChunkLimitGB)
    }

    // Global Banner (for Auth / Preferences window)
    public var bannerMessage: String? = nil
    public var bannerIsError: Bool = false

    private var authStreamTask: Task<Void, Never>?
    private var transferObserverID: UUID?
    private var activeAppObserver: NSObjectProtocol?
    private var attemptedThumbnailIDs: Set<String> = []
    private var hasShutDown: Bool = false
    private var daemonReloadTask: Task<Void, Never>?
    private var perfSaveTask: Task<Void, Never>?
    private var tempCleanupTask: Task<Void, Never>?
    private var lastE2EENotificationAt: Date = .distantPast
    private let mirrorFolderLock = NSLock()

    public init() {
        let cfg = AppConfiguration.fromBundle()
        self.config = cfg
        let resolvedPaths = AppPaths.resolved(appGroupID: cfg.appGroupID)
        self.paths = resolvedPaths
        try? resolvedPaths.ensureDirectoriesExist()

        let db: DatabaseManager
        do {
            db = try DatabaseManager(url: resolvedPaths.databaseURL)
        } catch {
            NSLog("CRITICAL: Failed to open App Group database at %@: %@", resolvedPaths.databaseURL.path, String(describing: error))
            let fallback = FileManager.default.temporaryDirectory.appendingPathComponent("folded_fallback.sqlite")
            db = try! DatabaseManager(url: fallback)
        }
        self.database = db
        self.keychain = KeychainVault()
        self.tdlib = TDLibService(paths: resolvedPaths)
        self.cacheManager = CacheManager(database: db, paths: resolvedPaths)
        self.spotlight = SpotlightIndexer()
        self.ocrEngine = OCREngine(spotlight: self.spotlight, cacheManager: self.cacheManager)
        self.registrar = FileProviderRegistrar()
        self.transferEngine = TransferEngine(
            database: db,
            tdlib: self.tdlib,
            cacheManager: self.cacheManager,
            ocrEngine: self.ocrEngine,
            registrar: self.registrar,
            paths: resolvedPaths
        )
        self.manifestSync = ManifestSyncService(
            database: db,
            tdlib: self.tdlib,
            registrar: self.registrar,
            paths: resolvedPaths
        )
        self.maintenanceEngine = CloudMaintenanceEngine(
            database: db,
            tdlib: self.tdlib,
            transferEngine: self.transferEngine,
            manifestSync: self.manifestSync,
            cacheManager: self.cacheManager,
            registrar: self.registrar,
            paths: resolvedPaths
        )
        self.updater = AppUpdaterService(
            repoSlug: cfg.githubRepo,
            currentVersionString: cfg.appVersion,
            paths: resolvedPaths
        )

        self.mirrorEngine = MirrorEngine(
            database: db,
            syncFileWithHashHandler: { [weak self] localURL, rule, relativeSubpath, precomputedSHA256 in
                guard let self else { return nil }
                return await self.handleMirroredFileUpload(
                    localURL: localURL,
                    rule: rule,
                    relativeSubpath: relativeSubpath,
                    precomputedSHA256: precomputedSHA256
                )
            },
            downloadFileHandler: { [weak self] file, destinationURL in
                guard let self else { return false }
                return await self.handleMirroredFileDownload(file: file, destinationURL: destinationURL)
            }
        )

        loadPersistedSettings()
        refreshAutostartState()
    }

    public var activeTransfers: [TransferItemSnapshot] {
        transfers.filter { !$0.isFinished }
    }

    public var activeTransferCount: Int {
        activeTransfers.count
    }

    public var isAuthenticated: Bool {
        if case .ready = authState, !needsOnboarding { return true }
        return false
    }

    // MARK: - Lifecycle Bootstrap

    public func bootstrap() async {
        // SwiftUI re-runs `.task` whenever the Settings window is closed and reopened;
        // bootstrap must execute strictly once per process lifetime so IPC lock & TDLib are never restarted.
        guard !hasBootstrapped else {
            ipcServer?.ensureHostLock()
            return
        }
        hasBootstrapped = true

        transferObserverID = await transferEngine.observeTransfers { [weak self] snapshots in
            Task { @MainActor in
                self?.transfers = snapshots
            }
        }

        await mirrorEngine.setStatusObserver { [weak self] in
            self?.scheduleDaemonStateReload()
        }

        // Start App Group IPC server so FoldedFileProvider.appex communicates reliably with our daemon
        startIPCServer()

        // Background sweep of stale `tmp/fp-*` files (> 1h old) on startup & every 30 minutes
        startPeriodicTempCleanup()

        // Start periodic GitHub Releases update checker if enabled
        if autoCheckUpdates {
            await updater.startPeriodicChecks { [weak self] in
                await self?.checkForUpdates(manual: false)
            }
        }

        // Refresh File Provider, Login Item & Storage Channel health whenever user returns from System Settings / Telegram
        activeAppObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshAutostartState()
                await self.refreshFileProviderStatus()
                if self.storageChatID != 0 {
                    await self.refreshStorageHubHealth()
                }
            }
        }

        let stream = await tdlib.authStateStream()
        authStreamTask?.cancel()
        authStreamTask = Task { [weak self] in
            for await state in stream {
                guard let self else { break }
                await self.handleAuthStateChange(state)
            }
        }

        if config.hasTelegramCredentials {
            do {
                try await tdlib.start(apiID: config.telegramAPIID, apiHash: config.telegramAPIHash)
            } catch {
                self.authState = .error(error.localizedDescription)
                showBanner(error.localizedDescription, isError: true)
            }
        } else if let savedIDStr = try? database.getSetting(key: "telegram_api_id"),
                  let savedID = Int(savedIDStr),
                  let savedHash = try? database.getSetting(key: "telegram_api_hash"),
                  savedID > 0, !savedHash.isEmpty {
            do {
                try await tdlib.start(apiID: savedID, apiHash: savedHash)
            } catch {
                self.authState = .error(error.localizedDescription)
                showBanner(error.localizedDescription, isError: true)
            }
        }
    }

    public func shutdownAsync() async {
        guard !hasShutDown else { return }
        hasShutDown = true

        authStreamTask?.cancel()
        authStreamTask = nil
        if let activeAppObserver {
            NotificationCenter.default.removeObserver(activeAppObserver)
            self.activeAppObserver = nil
        }

        // Disconnect Finder domain FIRST with native Google-Drive-style banner so Finder immediately
        // displays "Синхронизацию этих файлов можно выполнять, только если запущен Folded Cloud."
        // and refuses futile download requests while the app is closed.
        await registrar.disconnectDomain(reason: AppPaths.hostDisconnectedReason, temporary: true)

        ipcServer?.stop()
        ipcServer = nil
        tempCleanupTask?.cancel()
        tempCleanupTask = nil

        await updater.stopPeriodicChecks()
        await maintenanceEngine.shutdownForAppTermination()
        await mirrorEngine.stopAll()
        await manifestSync.stopBackgroundCrawler()
        await tdlib.shutdown()
    }

    public func shutdown() {
        Task { await shutdownAsync() }
    }

    private func runBoundedShutdown(maxMilliseconds: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            final class OnceFlag: @unchecked Sendable {
                var resumed = false
            }
            let flag = OnceFlag()
            let finish: @MainActor () -> Void = {
                guard !flag.resumed else { return }
                flag.resumed = true
                continuation.resume()
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(maxMilliseconds))
                finish()
            }
            Task { @MainActor in
                await self.shutdownAsync()
                finish()
            }
        }
    }

    public func configureManualAPICredentials(apiID: Int, apiHash: String) async {
        try? database.setSetting(key: "telegram_api_id", value: String(apiID))
        try? database.setSetting(key: "telegram_api_hash", value: apiHash)
        do {
            try await tdlib.start(apiID: apiID, apiHash: apiHash)
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    // MARK: - Auth & Onboarding

    private func handleAuthStateChange(_ state: TelegramAuthState) async {
        self.authState = state
        switch state {
        case .ready(let profile):
            self.userProfile = profile
            let hasSavedCustomChunkSetting = ((try? database.getSetting(key: "custom_chunk_limit_gb")) != nil)
            if !profile.isPremium && customChunkLimitGB > 1.9 {
                // Clamp saved 3.9 GB preset cleanly if Telegram Premium expired
                customChunkLimitGB = 1.9
                try? database.setSetting(key: "custom_chunk_limit_gb", value: "1.9")
            } else if profile.isPremium && !hasSavedCustomChunkSetting && customChunkLimitGB <= 1.9 {
                // Default fresh Premium logins to 3.9 GB without overriding an explicit user choice (0.5 / 1.0 / 1.9 GB)
                customChunkLimitGB = 3.9
            }
            await onAuthenticated(profile: profile)
        case .error(let msg):
            showBanner(msg, isError: true)
        default:
            break
        }
    }

    private func onAuthenticated(profile: TelegramUserProfile) async {
        isPreparingWorkspace = true
        defer { isPreparingWorkspace = false }

        if let savedChatStr = try? database.getSyncState(key: "storage_chat_id"),
           let chatID = Int64(savedChatStr), chatID != 0 {
            self.storageChatID = chatID
            self.hasSavedSession = true
            self.needsOnboarding = false
            await activateWorkspace(chatID: chatID, isPremium: profile.isPremium)
        } else {
            self.hasSavedSession = false
            self.availableChannels = (try? await tdlib.listUserChannels()) ?? []
            self.needsOnboarding = true
        }
    }

    public func refreshAvailableChannels() async {
        isLoadingChannels = true
        defer { isLoadingChannels = false }
        self.availableChannels = (try? await tdlib.listUserChannels()) ?? []
    }

    public func refreshStorageHubHealth() async {
        guard storageChatID != 0 else {
            storageHubHealth = .unknown
            return
        }
        let health = await tdlib.inspectStorageHubHealth(chatID: storageChatID)
        storageHubHealth = health
    }

    public func completeOnboardingStorageStep(
        useSavedMessages: Bool,
        channelID: Int64?,
        createNewChannelTitle: String?,
        enableE2EE: Bool,
        passphrase: String?
    ) async -> Bool {
        do {
            let chosenChatID: Int64
            if useSavedMessages {
                chosenChatID = try await tdlib.getSavedMessagesChatID()
            } else if let title = createNewChannelTitle, !title.trimmingCharacters(in: .whitespaces).isEmpty {
                let created = try await tdlib.createStorageChannel(title: title.trimmingCharacters(in: .whitespaces))
                chosenChatID = created.id
            } else if let channelID {
                // Server-side security check: only creator-owned private solo channels allowed!
                let validated = try await tdlib.validatePrivateSoloChannel(chatID: channelID)
                chosenChatID = validated.id
            } else {
                chosenChatID = try await tdlib.getSavedMessagesChatID()
            }

            if enableE2EE {
                try setupE2EEKey(passphrase: passphrase)
            } else {
                isE2EEEnabled = false
                try? database.setSetting(key: "e2ee_enabled", value: "0")
            }

            self.storageChatID = chosenChatID
            self.hasSavedSession = (chosenChatID != 0)
            await activateWorkspace(chatID: chosenChatID, isPremium: userProfile?.isPremium ?? false)
            return true
        } catch {
            showBanner(error.localizedDescription, isError: true)
            return false
        }
    }

    public func finishOnboarding(openFinder: Bool) async {
        needsOnboarding = false
        await refreshFileProviderStatus()
        if fileProviderStatus == .enabled {
            await registrar.signalChanges()
        }
        reloadDaemonState()
        if openFinder {
            if fileProviderStatus == .needsUserApproval {
                await openFileProviderSettings()
            } else {
                await revealInFinder()
            }
        }
    }

    private func activateWorkspace(chatID: Int64, isPremium: Bool) async {
        // Always load any stored Keychain master key even if `isE2EEEnabled` is currently OFF for new uploads,
        // so previously encrypted files continue to decrypt seamlessly!
        let activeKey = try? keychain.loadMasterKey()

        await manifestSync.setStorageChatID(
            chatID,
            encryptManifest: isManifestEncryptionEnabled,
            onFilesUpdated: { [weak self] in
                await MainActor.run {
                    self?.reloadDaemonState()
                    self?.prefetchCloudThumbnails()
                }
                if let self {
                    await self.mirrorEngine.pullCloudUpdatesForAllTwoWayMirrors()
                    await MainActor.run { self.reloadMirrors() }
                }
            },
            onEncryptedManifestKeyRequired: { [weak self] in
                await MainActor.run {
                    self?.manifestRequiresRecoveryKey = true
                }
            },
            onManifestDecryptionState: { [weak self] keyRequired, wasEncrypted in
                await MainActor.run {
                    self?.manifestRequiresRecoveryKey = keyRequired
                    if wasEncrypted {
                        self?.isManifestEncryptionEnabled = true
                    }
                }
            }
        )
        await transferEngine.configure(
            storageChatID: chatID,
            isPremium: isPremium,
            maxConcurrentChunks: maxConcurrentChunks,
            customChunkLimitGB: customChunkLimitGB,
            encryptionEnabled: isE2EEEnabled,
            masterKey: activeKey
        ) { [weak self] in
            await self?.manifestSync.schedulePushManifest()
        }
        await cacheManager.updateMaxCacheBytes(Int64(maxCacheGB * 1024 * 1024 * 1024))

        // Always ensure File Provider domain is registered for Finder
        let needsOneTimeFPReset = ((try? database.getSyncState(key: "fp_clean_v2")) != "1")
        if needsOneTimeFPReset {
            try? await registrar.resetAndRegisterDomain()
            try? database.setSyncState(key: "fp_clean_v2", value: "1")
        } else {
            try? await registrar.registerDomain()
        }
        await refreshFileProviderStatus()

        // Open the Storage Hub chat in TDLib FIRST and subscribe to both health changes & live incoming messages.
        // Keeping a private channel open via `openChat` is required for TDLib to hydrate history & deliver live updates.
        await tdlib.setActiveStorageChat(
            chatID: chatID,
            onHealthChange: { [weak self] in
                Task { @MainActor in
                    await self?.refreshStorageHubHealth()
                }
            },
            onRemoteActivity: { [weak self] in
                guard let self else { return }
                Task {
                    await self.manifestSync.scheduleRemoteRefresh()
                }
            }
        )
        await refreshStorageHubHealth()

        // Pull latest manifest & discover recent files in Storage Hub (works identically for channels & Saved Messages)
        isSyncingManifest = true
        _ = try? await manifestSync.pullManifest()
        await manifestSync.crawlExternalDocumentsOnce()
        isSyncingManifest = false

        // Always signal Finder after initial pull (and send a follow-up signal if the FP domain was just reset
        // so macOS fileproviderd never misses the initial working-set enumeration while spinning up).
        if fileProviderStatus == .enabled {
            await registrar.signalChanges()
            if needsOneTimeFPReset {
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(1500))
                    await self?.registrar.signalChanges()
                }
            }
        }

        await manifestSync.startBackgroundCrawler()
        await mirrorEngine.startAll()

        await maintenanceEngine.configure(
            storageChatID: chatID,
            onProgressChanged: { [weak self] snap in
                await MainActor.run {
                    self?.maintenanceSnapshot = snap
                }
            },
            onPauseMirrors: { [weak self] in
                guard let self else { return }
                await self.mirrorEngine.stopAll()
            },
            onResumeMirrors: { [weak self] in
                guard let self else { return }
                await self.mirrorEngine.startAll()
                await MainActor.run { self.reloadMirrors() }
            },
            onMaintenanceCompleted: { [weak self] completedJob, rotatedNewRecoveryKey in
                await MainActor.run {
                    guard let self else { return }
                    self.reloadDaemonState()
                    self.refreshStorageFormatAudit(checkRemoteLegacyV1: false)
                    if let rotatedNewRecoveryKey {
                        self.lastGeneratedRecoveryKey = rotatedNewRecoveryKey
                    }
                    let msg: String
                    if completedJob.operation == .rotateKey {
                        msg = L10n.tr("maint.banner.keyRotated", Int64(completedJob.completedFiles))
                    } else if completedJob.failedFiles > 0 || completedJob.skippedFiles > 0 {
                        msg = L10n.tr(
                            "maint.banner.doneWithNotes",
                            Int64(completedJob.completedFiles),
                            Int64(completedJob.skippedFiles),
                            Int64(completedJob.failedFiles)
                        )
                    } else {
                        msg = L10n.tr("maint.banner.done", Int64(completedJob.completedFiles))
                    }
                    self.showBanner(msg)
                }
            }
        )
        await maintenanceEngine.recoverOnStartup()
        reloadDaemonState()
        refreshStorageFormatAudit(checkRemoteLegacyV1: true)
        prefetchCloudThumbnails()
    }

    public func refreshFileProviderStatus() async {
        let previous = fileProviderStatus
        var current = await registrar.checkStatus()

        // If user is authenticated and Finder domain was removed/unregistered externally, auto-register it back!
        if current == .notRegistered && storageChatID != 0 {
            try? await registrar.registerDomain()
            current = await registrar.checkStatus()
        }

        fileProviderStatus = current
        if current == .enabled && storageChatID != 0 {
            await registrar.ensureConnected()
        }
        if previous != .enabled && current == .enabled {
            await registrar.signalChanges()
        }
    }

    public func openFileProviderSettings() async {
        await registrar.openSystemSettingsForExtensions()
    }

    public func requestQRCode() async {
        do {
            try await tdlib.requestQRCodeLogin()
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func submitPhone(_ phone: String) async {
        do {
            try await tdlib.submitPhoneNumber(phone)
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func switchToPhoneLogin() async {
        do {
            try await tdlib.resetToPhoneLogin()
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func submitCode(_ code: String) async {
        do {
            try await tdlib.submitAuthCode(code)
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func submitPassword(_ password: String) async {
        do {
            try await tdlib.submitPassword(password)
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func logout() async {
        await maintenanceEngine.cancelJob()
        await transferEngine.cancelAllActive()
        await mirrorEngine.stopAll()
        await manifestSync.stopBackgroundCrawler()
        await tdlib.clearActiveStorageChat()
        await registrar.unregisterDomain()
        try? await cacheManager.clearAllCache()
        try? FileManager.default.removeItem(at: paths.thumbnailsDirectory)
        try? FileManager.default.removeItem(at: paths.tempDirectory)
        try? FileManager.default.removeItem(at: paths.rootDirectory.appendingPathComponent(FoldedManifestV2.fileName))
        try? FileManager.default.removeItem(at: paths.rootDirectory.appendingPathComponent(FoldedManifestV2.encryptedFileName))
        keychain.deletePendingRotationKey()
        try? paths.ensureDirectoriesExist()
        try? database.purgeAllUserData()
        await spotlight.purgeAll()
        await tdlib.fullLogoutAndReset()

        userProfile = nil
        storageChatID = 0
        hasSavedSession = false
        storageHubHealth = .unknown
        needsOnboarding = false
        fileProviderStatus = .notRegistered
        mirrorRules = []
        mirrorRuntimeStatuses = [:]
        mirrorFolderStats = [:]
        mirrorCloudDisplayNames = [:]
        maintenanceSnapshot = nil
        storageFormatAudit = .empty
        manifestRequiresRecoveryKey = false
        daemonReloadTask?.cancel()
        daemonReloadTask = nil
        transfers = []
        attemptedThumbnailIDs.removeAll()
        reloadStats()
        showBanner(L10n.tr("banner.signedOut"))
    }

    // MARK: - E2EE Vault & Recovery Key

    public func setupE2EEKey(passphrase: String? = nil) throws {
        let key: SymmetricKey
        if let passphrase, !passphrase.isEmpty {
            let salt = CryptoEngine.generateFileSalt()
            key = try KeychainVault.deriveKey(passphrase: passphrase, salt: salt)
        } else if let existing = try? keychain.loadMasterKey() {
            key = existing
        } else {
            key = CryptoEngine.generateMasterKey()
        }
        try keychain.saveMasterKey(key)
        isE2EEEnabled = true
        try? database.setSetting(key: "e2ee_enabled", value: "1")
        lastGeneratedRecoveryKey = KeychainVault.exportRecoveryKey(key)
        Task {
            await transferEngine.updateEncryption(enabled: true, masterKey: key)
        }
    }

    public func setE2EEEnabled(_ enabled: Bool) async {
        if enabled {
            do {
                try setupE2EEKey()
                showBanner(L10n.tr("banner.e2eeEnabled"))
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
        } else {
            isE2EEEnabled = false
            try? database.setSetting(key: "e2ee_enabled", value: "0")
            // Retain stored master key in memory so previously encrypted files still open seamlessly!
            let existingReadKey = try? keychain.loadMasterKey()
            await transferEngine.updateEncryption(enabled: false, masterKey: existingReadKey)
            showBanner(L10n.tr("banner.e2eeDisabled"))
        }
    }

    public func revealRecoveryKeyWithTouchID() async -> String? {
        do {
            try await keychain.authenticateWithBiometrics(reason: L10n.tr("keychain.revealReason"))
            let key = try keychain.loadMasterKey()
            return KeychainVault.exportRecoveryKey(key)
        } catch {
            showBanner(error.localizedDescription, isError: true)
            return nil
        }
    }

    public func importRecoveryKey(_ formatted: String) throws {
        let key = try KeychainVault.importRecoveryKey(formatted)
        if let previous = try? keychain.loadMasterKey(),
           KeychainVault.keyFingerprint(previous) != KeychainVault.keyFingerprint(key) {
            try? keychain.archiveKeyToRetiredRing(previous)
        }
        try keychain.saveMasterKey(key)
        isE2EEEnabled = true
        try? database.setSetting(key: "e2ee_enabled", value: "1")
        Task {
            await transferEngine.updateEncryption(enabled: true, masterKey: key)
            if self.storageChatID != 0 {
                _ = try? await self.manifestSync.pullManifest(force: true)
                self.reloadDaemonState()
                self.refreshStorageFormatAudit(checkRemoteLegacyV1: false)
            }
        }
        showBanner(L10n.tr("banner.keyImported"))
    }

    // MARK: - Cloud Thumbnails for Finder (NSFileProviderThumbnailing)

    public func thumbnailURL(for fileID: String) -> URL {
        let safeID = SafePathValidator.safeIdentifierComponent(fileID)
        return paths.thumbnailsDirectory.appendingPathComponent("\(safeID).jpg", isDirectory: false)
    }

    /// Ensures a lightweight JPEG thumbnail exists in the shared App Group for Finder to display before download.
    public func ensureThumbnail(forFileID fileID: String) async -> String? {
        let dest = thumbnailURL(for: fileID)
        if FileManager.default.fileExists(atPath: dest.path) {
            return dest.path
        }
        guard let file = try? database.fetchFile(id: fileID),
              !file.isEncrypted,
              (file.isImage || file.isVideo || file.isPDF || file.resolvedUTType.conforms(to: .audio)),
              let chunks = try? database.fetchChunks(fileID: fileID),
              let first = chunks.first else {
            return nil
        }
        if let thumbData = await tdlib.downloadMessageThumbnail(chatID: first.chatID, messageID: first.messageID) {
            if (try? thumbData.write(to: dest, options: .atomic)) != nil {
                return dest.path
            }
        }
        return nil
    }

    /// Background prefetch of tiny Telegram thumbnails (5–25 KB) so Finder shows crisp covers immediately.
    public func prefetchCloudThumbnails() {
        let mediaFiles = (try? database.listFiles(category: .all, limit: 250)) ?? []
        let candidates = mediaFiles.filter { file in
            guard !file.isEncrypted else { return false }
            guard file.isImage || file.isVideo || file.isPDF || file.resolvedUTType.conforms(to: .audio) else { return false }
            if attemptedThumbnailIDs.contains(file.id) { return false }
            return !FileManager.default.fileExists(atPath: thumbnailURL(for: file.id).path)
        }
        guard !candidates.isEmpty else { return }
        for c in candidates { attemptedThumbnailIDs.insert(c.id) }

        Task(priority: .background) { [weak self] in
            guard let self else { return }
            for file in candidates {
                _ = await self.ensureThumbnail(forFileID: file.id)
            }
        }
    }

    // MARK: - File Provider IPC Server (App Group SQLite + Darwin Notifications)

    private func startIPCServer() {
        // Always stop & release any previous server's host_running.lock BEFORE starting a new one
        self.ipcServer?.stop()
        self.ipcServer = nil

        let server = AppGroupIPCServer(database: database, hostLockURL: paths.hostLockURL) { [weak self] request, progress in
            guard let self else { return .error(L10n.tr("ipc.err.appUnavailable")) }
            return try await self.handleIPCRequest(request, reportProgress: progress)
        }
        server.start()
        self.ipcServer = server
    }

    private func handleIPCRequest(
        _ request: IPCRequest,
        reportProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> IPCMessage {
        switch request {
        case .ping:
            let authed = await MainActor.run { self.isAuthenticated }
            return .pong(isAuthenticated: authed)

        case .fetchFile(let fileID, let destinationPath):
            guard SafePathValidator.isPathInside(directory: paths.tempDirectory, candidatePath: destinationPath) else {
                return .error(L10n.tr("ipc.err.destOutsideTemp"))
            }
            let destURL = URL(fileURLWithPath: destinationPath)
            do {
                let localURL = try await transferEngine.downloadFile(
                    fileID: fileID,
                    destinationURL: destURL,
                    priority: .finderImmediate,
                    onProgress: reportProgress
                )
                await MainActor.run { self.reloadStats() }
                return .fileReady(filePath: localURL.path)
            } catch {
                if !(error is CancellationError) {
                    let isMissingKey = (error as? KeychainVaultError) == .keyNotFound
                        || (error as? CryptoEngineError) == .authenticationFailed
                    await MainActor.run {
                        self.showBanner(error.localizedDescription, isError: true)
                        if isMissingKey {
                            self.notifyMissingEncryptionKey(message: error.localizedDescription)
                        }
                    }
                }
                throw error
            }

        case .fetchThumbnail(let fileID):
            let path = await ensureThumbnail(forFileID: fileID)
            return .thumbnailReady(filePath: path)

        case .uploadFile(let sourcePath, let parentFolderID, let fileName, let replacingFileID):
            guard SafePathValidator.isPathInside(directory: paths.tempDirectory, candidatePath: sourcePath) else {
                return .error(L10n.tr("ipc.err.srcOutsideTemp"))
            }
            let cleanName = SafePathValidator.sanitizeFileName(fileName, fallback: "File")
            let record = try await transferEngine.uploadFile(
                sourceURL: URL(fileURLWithPath: sourcePath),
                folderID: parentFolderID,
                overrideFileName: cleanName,
                replacingFileID: replacingFileID,
                keepVersionHistory: true,
                priority: .finderImmediate,
                onProgress: reportProgress
            )
            await MainActor.run { self.reloadStats() }
            return .fileCreated(record)

        case .createFolder(let name, let parentFolderID):
            let cleanName = SafePathValidator.sanitizeFileName(name, fallback: "Folder")
            let folder = try database.saveFolder(FolderRecord(name: cleanName, parentID: parentFolderID))
            await registrar.signalChanges()
            await manifestSync.schedulePushManifest()
            await MainActor.run { self.reloadStats() }
            return .folderCreated(folder)

        case .renameItem(let itemID, let isFolder, let newName):
            let cleanName = SafePathValidator.sanitizeFileName(newName, fallback: isFolder ? "Folder" : "File")
            if isFolder {
                _ = try database.renameFolder(id: itemID, newName: cleanName)
            } else {
                _ = try database.renameFile(id: itemID, newName: cleanName)
            }
            await registrar.signalChanges()
            await manifestSync.schedulePushManifest()
            return .ok

        case .moveItem(let itemID, let isFolder, let newParentID):
            if isFolder {
                _ = try database.moveFolder(id: itemID, newParentID: newParentID)
            } else {
                _ = try database.moveFile(id: itemID, newFolderID: newParentID)
            }
            await registrar.signalChanges()
            await manifestSync.schedulePushManifest()
            return .ok

        case .deleteItem(let itemID, let isFolder, let permanent):
            if isFolder {
                if permanent {
                    let result = try database.permanentlyDeleteFolder(id: itemID)
                    for fid in result.deletedFileIDs {
                        await cacheManager.removeCachedFile(fileID: fid)
                    }
                    let grouped = Dictionary(grouping: result.unreferencedChunks, by: \.chatID)
                    for (chatID, list) in grouped {
                        try? await tdlib.deleteMessages(chatID: chatID, messageIDs: list.map(\.messageID))
                    }
                } else {
                    try database.softDeleteFolder(id: itemID)
                }
            } else {
                if permanent {
                    let chunks = try database.permanentlyDeleteFileWithVersions(id: itemID)
                    await cacheManager.removeCachedFile(fileID: itemID)
                    let grouped = Dictionary(grouping: chunks, by: \.chatID)
                    for (chatID, list) in grouped {
                        try? await tdlib.deleteMessages(chatID: chatID, messageIDs: list.map(\.messageID))
                    }
                } else {
                    try database.softDeleteFile(id: itemID)
                }
            }
            await registrar.signalChanges()
            await manifestSync.schedulePushManifest()
            if isFolder {
                await mirrorEngine.syncWithCloudFolderStates()
            }
            await MainActor.run { self.reloadDaemonState() }
            return .ok

        case .restoreItem(let itemID, let isFolder):
            if isFolder {
                try database.restoreFolder(id: itemID)
            } else {
                try database.restoreDeletedFile(id: itemID)
            }
            await registrar.signalChanges()
            await manifestSync.schedulePushManifest()
            if isFolder {
                await mirrorEngine.syncWithCloudFolderStates()
                await mirrorEngine.pullCloudUpdatesForAllTwoWayMirrors()
            }
            await MainActor.run { self.reloadDaemonState() }
            return .ok
        }
    }

    public func bringMainWindowToFront() {
        NSApp.setActivationPolicy(.regular)
        if let opener = mainWindowOpener {
            opener()
        } else {
            NotificationCenter.default.post(name: Self.openMainWindowNotification, object: nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Telemetry & Mirrors

    /// Coalesced off-MainActor state refresh used during rapid mirror/transfer bursts so SQLite queries
    /// never block UI scrolling, clicks, or animations.
    public nonisolated func scheduleDaemonStateReload(debounceMilliseconds: Int = 400) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.daemonReloadTask?.cancel()
            self.daemonReloadTask = Task(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .milliseconds(debounceMilliseconds))
                guard !Task.isCancelled, let self else { return }
                await self.performOffMainDaemonReload()
            }
        }
    }

    public func reloadDaemonState() {
        daemonReloadTask?.cancel()
        daemonReloadTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.performOffMainDaemonReload()
        }
    }

    public func reloadStats() {
        let db = self.database
        Task.detached(priority: .utility) { [weak self] in
            guard let stats = try? db.fetchStorageStats() else { return }
            await MainActor.run { [weak self] in
                self?.storageStats = stats
            }
        }
    }

    // MARK: - Storage Maintenance, Manifest Upgrade & Bulk E2EE

    public func refreshStorageFormatAudit(checkRemoteLegacyV1: Bool = false) {
        let db = self.database
        let chatID = self.storageChatID
        let targetChunk = self.currentTargetChunkBytes
        let sync = self.manifestSync
        let currentHasV1 = self.storageFormatAudit.hasLegacyV1Manifest

        Task.detached(priority: .utility) { [weak self] in
            let (files, chunkCounts) = (try? db.fetchStorageAuditInputs(storageChatID: chatID)) ?? ([], [:])
            let hasV1: Bool
            if checkRemoteLegacyV1 && chatID != 0 {
                hasV1 = await sync.hasLegacyV1ManifestInChat()
            } else {
                hasV1 = currentHasV1
            }
            let audit = StorageMaintenancePolicy.audit(
                files: files,
                chunkCounts: chunkCounts,
                targetChunkSize: targetChunk,
                hasLegacyV1Manifest: hasV1
            )
            await MainActor.run { [weak self] in
                self?.storageFormatAudit = audit
            }
        }
    }

    public func previewMaintenanceSelection(
        operation: MaintenanceOperation,
        options: MaintenanceOptions
    ) async -> (files: [FileRecord], totalBytes: Int64, peakSSDBytes: Int64, availableWithCacheBytes: Int64?) {
        let db = self.database
        let chatID = self.storageChatID
        let tempDir = self.paths.tempDirectory
        let cachedBytes = self.storageStats.cachedBytes
        let willEncrypt: Bool = {
            switch operation {
            case .encryptAll, .rotateKey: return true
            case .decryptAll: return false
            case .reformatStorage: return options.applyEncryption
            }
        }()
        return await Task.detached(priority: .utility) {
            let (files, chunkCounts) = (try? db.fetchStorageAuditInputs(storageChatID: chatID)) ?? ([], [:])
            let allowedFolders: Set<String>?
            if operation != .rotateKey, let rootFolderID = options.scopeFolderID, !rootFolderID.isEmpty {
                let allFolders = (try? db.fetchAllActiveFolders()) ?? []
                allowedFolders = StorageMaintenancePolicy.resolveSubtreeFolderIDs(
                    rootFolderID: rootFolderID,
                    folders: allFolders
                )
            } else {
                allowedFolders = nil
            }
            let eligible = StorageMaintenancePolicy.selectEligibleFiles(
                operation: operation,
                options: options,
                files: files,
                chunkCounts: chunkCounts,
                allowedFolderIDs: allowedFolders
            )
            let bytes = eligible.reduce(Int64(0)) { $0 + $1.size }
            let peak = DiskSpaceGuard.maxMaintenanceBatchPeakBytes(
                files: eligible,
                targetChunkSize: options.targetChunkSize,
                willEncrypt: willEncrypt
            )
            let avail = DiskSpaceGuard.availableBytes(at: tempDir).map { $0 + max(0, cachedBytes) }
            return (eligible, bytes, peak, avail)
        }.value
    }

    public func startMaintenance(operation: MaintenanceOperation, options: MaintenanceOptions) async {
        guard storageChatID != 0 else { return }

        // Special handling for Master Key Rotation
        if operation == .rotateKey {
            guard !manifestRequiresRecoveryKey else {
                showBanner(L10n.tr("error.manifest.keyRequired"), isError: true)
                return
            }
            guard keychain.hasMasterKey() else {
                showBanner(L10n.tr("maint.err.noKeyForDecrypt"), isError: true)
                return
            }
            // Key rotation ALWAYS covers historical encrypted versions so no version stays stranded on the old key
            var rotateOpts = options
            rotateOpts.includeVersions = true
            rotateOpts.scopeFolderID = nil
            rotateOpts.applyEncryption = true

            let preview = await previewMaintenanceSelection(operation: .rotateKey, options: rotateOpts)
            if preview.files.isEmpty {
                // Zero encrypted files -> instant zero-network key rotation!
                do {
                    let newKey = CryptoEngine.generateMasterKey()
                    try keychain.savePendingRotationKey(newKey)
                    let promoted = try keychain.promotePendingRotationKeyToActive()
                    await transferEngine.updateEncryption(enabled: isE2EEEnabled, masterKey: promoted)
                    if isManifestEncryptionEnabled {
                        try await manifestSync.pushManifestNow()
                    }
                    let exportedKey = KeychainVault.exportRecoveryKey(promoted)
                    showBanner(L10n.tr("maint.banner.keyRotatedInstant"))
                    try? await Task.sleep(for: .milliseconds(350))
                    lastGeneratedRecoveryKey = exportedKey
                } catch {
                    showBanner(error.localizedDescription, isError: true)
                }
                return
            }
            // Stage a fresh pending rotation key BEFORE touching any file (leaving active master key intact!)
            do {
                if keychain.loadPendingRotationKey() == nil {
                    let newKey = CryptoEngine.generateMasterKey()
                    try keychain.savePendingRotationKey(newKey)
                }
                try await maintenanceEngine.startJob(operation: .rotateKey, options: rotateOpts, files: preview.files)
            } catch {
                showBanner(error.localizedDescription, isError: true)
            }
            return
        }

        // Ensure master key exists for operations that encrypt or decrypt
        let needsKey = (operation == .encryptAll || operation == .decryptAll || (operation == .reformatStorage && options.applyEncryption))
        var freshlyGeneratedRecoveryKey: String? = nil
        if needsKey && !keychain.hasMasterKey() {
            if operation == .decryptAll {
                showBanner(L10n.tr("maint.err.noKeyForDecrypt"), isError: true)
                return
            }
            do {
                try setupE2EEKey()
                // Hold RecoveryKeySheet presentation briefly so macOS finishes dismissing StorageMaintenanceSheet first!
                freshlyGeneratedRecoveryKey = lastGeneratedRecoveryKey
                lastGeneratedRecoveryKey = nil
            } catch {
                showBanner(error.localizedDescription, isError: true)
                return
            }
        }

        let preview = await previewMaintenanceSelection(operation: operation, options: options)
        guard !preview.files.isEmpty else {
            if let freshlyGeneratedRecoveryKey {
                try? await Task.sleep(for: .milliseconds(350))
                lastGeneratedRecoveryKey = freshlyGeneratedRecoveryKey
            }
            showBanner(L10n.tr("maint.banner.nothingToProcess"))
            return
        }

        do {
            try await maintenanceEngine.startJob(operation: operation, options: options, files: preview.files)
            if let freshlyGeneratedRecoveryKey {
                try? await Task.sleep(for: .milliseconds(350))
                lastGeneratedRecoveryKey = freshlyGeneratedRecoveryKey
            }
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func setManifestEncryptionEnabled(_ enabled: Bool) async {
        guard !manifestRequiresRecoveryKey else {
            showBanner(L10n.tr("error.manifest.keyRequired"), isError: true)
            return
        }
        let previous = isManifestEncryptionEnabled

        if enabled && !keychain.hasMasterKey() {
            do {
                try setupE2EEKey()
            } catch {
                showBanner(error.localizedDescription, isError: true)
                return
            }
        }

        // Apply remotely FIRST (fail-closed): if offline or Telegram upload fails, revert cleanly!
        await manifestSync.setEncryptManifest(enabled)
        do {
            if storageChatID != 0 {
                try await manifestSync.pushManifestNow()
            }
            isManifestEncryptionEnabled = enabled
            try? database.setSetting(key: "encrypt_manifest", value: enabled ? "1" : "0")
            showBanner(enabled ? L10n.tr("maint.banner.manifestEncEnabled") : L10n.tr("maint.banner.manifestEncDisabled"))
        } catch {
            await manifestSync.setEncryptManifest(previous)
            isManifestEncryptionEnabled = previous
            try? database.setSetting(key: "encrypt_manifest", value: previous ? "1" : "0")
            showBanner(L10n.tr("maint.err.manifestEncFailed", error.localizedDescription), isError: true)
        }
    }

    public func retryFailedMaintenance() async {
        await maintenanceEngine.retryFailedItems()
    }

    public func pauseMaintenance() async {
        await maintenanceEngine.pauseJob()
        refreshStorageFormatAudit(checkRemoteLegacyV1: false)
    }

    public func resumeMaintenance() async {
        await maintenanceEngine.resumeJob()
    }

    public func cancelMaintenance() async {
        await maintenanceEngine.cancelJob()
        reloadDaemonState()
        refreshStorageFormatAudit(checkRemoteLegacyV1: false)
        showBanner(L10n.tr("maint.banner.cancelled"))
    }

    public func rebuildManifestToLatest(deleteLegacyV1: Bool) async {
        guard !isRebuildingManifest, storageChatID != 0 else { return }
        isRebuildingManifest = true
        defer { isRebuildingManifest = false }
        do {
            let report = try await manifestSync.rebuildAndUpgradeManifest(deleteLegacyV1: deleteLegacyV1)
            reloadDaemonState()
            refreshStorageFormatAudit(checkRemoteLegacyV1: true)
            if report.deletedLegacyV1Count > 0 {
                showBanner(L10n.tr("maint.banner.manifestRebuiltCleanedV1", Int64(report.filesCount), Int64(report.deletedLegacyV1Count)))
            } else {
                showBanner(L10n.tr("maint.banner.manifestRebuilt", Int64(report.filesCount)))
            }
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func reloadMirrors() {
        let db = self.database
        let engine = self.mirrorEngine
        Task.detached(priority: .utility) { [weak self] in
            let rules = (try? db.listMirrorRules()) ?? []
            var stats: [String: DatabaseManager.FolderStats] = [:]
            var displayNames: [String: String] = [:]
            for rule in rules {
                if let st = try? db.fetchFolderStats(folderID: rule.remoteFolderID) {
                    stats[rule.id] = st
                }
                if let chain = try? db.folderPath(for: rule.remoteFolderID), !chain.isEmpty {
                    displayNames[rule.remoteFolderID] = chain.map(\.name).joined(separator: " / ")
                }
            }
            var runtimes: [String: MirrorRuntimeStatus] = [:]
            if let engine {
                for rule in rules {
                    runtimes[rule.id] = await engine.runtimeStatus(for: rule.id)
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.mirrorRules != rules { self.mirrorRules = rules }
                if self.mirrorFolderStats != stats { self.mirrorFolderStats = stats }
                if self.mirrorCloudDisplayNames != displayNames { self.mirrorCloudDisplayNames = displayNames }
                if self.mirrorRuntimeStatuses != runtimes { self.mirrorRuntimeStatuses = runtimes }
            }
        }
    }

    private func performOffMainDaemonReload() async {
        let db = self.database
        let engine = self.mirrorEngine
        let snapshot = await Task.detached(priority: .utility) { () -> (StorageStats?, [MirrorRuleRecord], [String: DatabaseManager.FolderStats], [String: String], [String: MirrorRuntimeStatus]) in
            let storageStats = try? db.fetchStorageStats()
            let rules = (try? db.listMirrorRules()) ?? []
            var folderStats: [String: DatabaseManager.FolderStats] = [:]
            var displayNames: [String: String] = [:]
            for rule in rules {
                if let st = try? db.fetchFolderStats(folderID: rule.remoteFolderID) {
                    folderStats[rule.id] = st
                }
                if let chain = try? db.folderPath(for: rule.remoteFolderID), !chain.isEmpty {
                    displayNames[rule.remoteFolderID] = chain.map(\.name).joined(separator: " / ")
                }
            }
            var runtimes: [String: MirrorRuntimeStatus] = [:]
            if let engine {
                for rule in rules {
                    runtimes[rule.id] = await engine.runtimeStatus(for: rule.id)
                }
            }
            return (storageStats, rules, folderStats, displayNames, runtimes)
        }.value

        if let st = snapshot.0, self.storageStats != st { self.storageStats = st }
        if self.mirrorRules != snapshot.1 { self.mirrorRules = snapshot.1 }
        if self.mirrorFolderStats != snapshot.2 { self.mirrorFolderStats = snapshot.2 }
        if self.mirrorCloudDisplayNames != snapshot.3 { self.mirrorCloudDisplayNames = snapshot.3 }
        if self.mirrorRuntimeStatuses != snapshot.4 { self.mirrorRuntimeStatuses = snapshot.4 }
    }

    public struct CloudFolderChoice: Identifiable, Hashable, Sendable {
        public let folder: FolderRecord
        public let displayPath: String
        public var id: String { folder.id }
    }

    public func listAvailableCloudFolders() -> [CloudFolderChoice] {
        let all = (try? database.listAllActiveFolders()) ?? []
        return all.map { folder in
            let chain = (try? database.folderPath(for: folder.id)) ?? [folder]
            let display = chain.map(\.name).joined(separator: " / ")
            return CloudFolderChoice(folder: folder, displayPath: display)
        }.sorted { $0.displayPath.localizedCaseInsensitiveCompare($1.displayPath) == .orderedAscending }
    }

    public func cloudFolderDisplayName(for folderID: String) -> String {
        guard let chain = try? database.folderPath(for: folderID), !chain.isEmpty else {
            return L10n.tr("common.cloudFolder")
        }
        return chain.map(\.name).joined(separator: " / ")
    }

    public func addMirrorRule(
        localURL: URL,
        remoteFolderName: String,
        existingRemoteFolderID: String? = nil,
        syncMode: MirrorSyncMode = .twoWay,
        keepHistory: Bool,
        ignorePatterns: String? = nil
    ) async {
        do {
            if let validationError = MirrorPathGuard.validateMirrorLocalURL(
                localURL,
                appRootDirectory: paths.rootDirectory,
                existingMirrorPaths: mirrorRules.map(\.localPath)
            ) {
                showBanner(validationError.localizedDescription, isError: true)
                return
            }

            try FileManager.default.createDirectory(at: localURL, withIntermediateDirectories: true)

            let cleanFolderName = SafePathValidator.sanitizeFileName(remoteFolderName, fallback: "Mirror")
            let targetFolder: FolderRecord
            if let existingID = existingRemoteFolderID,
               let found = try database.fetchFolder(id: existingID) {
                targetFolder = found
            } else {
                targetFolder = try database.saveFolder(FolderRecord(name: cleanFolderName, parentID: nil))
                await manifestSync.schedulePushManifest()
            }

            var rule = MirrorRuleRecord(
                localPath: localURL.path,
                remoteFolderID: targetFolder.id,
                syncMode: syncMode,
                keepHistory: keepHistory,
                enabled: true
            )
            if let ignorePatterns, !ignorePatterns.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rule.ignorePatterns = ignorePatterns
            }
            try database.saveMirrorRule(rule)
            await registrar.signalChanges()
            await mirrorEngine.startWatching(rule: rule)
            await mirrorEngine.triggerInitialScan(for: rule)
            reloadMirrors()
            reloadStats()
            showBanner(L10n.tr("banner.mirrorStarted", localURL.lastPathComponent))
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func updateMirrorRule(_ rule: MirrorRuleRecord) async {
        try? database.saveMirrorRule(rule)
        if rule.enabled {
            await mirrorEngine.startWatching(rule: rule)
            if rule.syncMode == .twoWay {
                await mirrorEngine.triggerInitialScan(for: rule)
            }
        } else {
            await mirrorEngine.stopWatching(ruleID: rule.id)
        }
        reloadMirrors()
    }

    public func toggleMirrorRule(_ rule: MirrorRuleRecord) async {
        var updated = rule
        updated.enabled.toggle()
        await updateMirrorRule(updated)
    }

    public func deleteMirrorRule(_ rule: MirrorRuleRecord) async {
        await mirrorEngine.stopWatching(ruleID: rule.id)
        try? database.deleteMirrorRule(id: rule.id)
        reloadMirrors()
    }

    public func restoreMirrorCloudFolder(_ rule: MirrorRuleRecord) async {
        do {
            try database.restoreFolder(id: rule.remoteFolderID)
            await registrar.signalChanges()
            await manifestSync.schedulePushManifest()
            await mirrorEngine.syncWithCloudFolderStates()
            await mirrorEngine.triggerInitialScan(for: rule)
            reloadDaemonState()
            showBanner(L10n.tr("banner.mirrorRestored"))
        } catch {
            showBanner(L10n.tr("banner.mirrorRestoreFailed", error.localizedDescription), isError: true)
        }
    }

    public func revealMirrorCloudFolderInFinder(_ rule: MirrorRuleRecord) async {
        await registrar.revealFolderInFinder(folderID: rule.remoteFolderID)
    }

    // MARK: - File Version Preview, Export & Restore

    public func previewFileVersion(_ version: FileRecord) async {
        do {
            let safeName = SafePathValidator.sanitizeFileName(version.name, fallback: "File")
            let safeID = SafePathValidator.safeIdentifierComponent(String(version.id.prefix(8)))
            let tempURL = paths.tempDirectory.appendingPathComponent("preview-v\(version.versionNumber)-\(safeID)-\(safeName)")
            let localURL = try await transferEngine.downloadFile(
                fileID: version.id,
                destinationURL: tempURL,
                priority: .userInteractive
            )
            NSWorkspace.shared.open(localURL)
        } catch {
            showBanner(L10n.tr("banner.versionOpenFailed", Int64(version.versionNumber), error.localizedDescription), isError: true)
        }
    }

    public func exportFileVersion(_ version: FileRecord, to destURL: URL) async {
        do {
            _ = try await transferEngine.downloadFile(
                fileID: version.id,
                destinationURL: destURL,
                priority: .userInteractive
            )
            NSWorkspace.shared.activateFileViewerSelecting([destURL])
            showBanner(L10n.tr("banner.versionSaved", Int64(version.versionNumber)))
        } catch {
            showBanner(L10n.tr("banner.versionSaveFailed", error.localizedDescription), isError: true)
        }
    }

    public func restoreFileVersion(_ version: FileRecord) async -> FileRecord? {
        do {
            guard let restored = try database.restoreFileVersion(versionID: version.id) else {
                return nil
            }
            await registrar.signalChanges()
            await manifestSync.schedulePushManifest()
            await mirrorEngine.applyRestoredVersionToMirrors(file: restored)
            reloadDaemonState()
            showBanner(L10n.tr("banner.versionRestored", Int64(restored.versionNumber), restored.name))
            return restored
        } catch {
            showBanner(L10n.tr("banner.versionRestoreFailed", error.localizedDescription), isError: true)
            return nil
        }
    }

    private nonisolated func ensureMirrorTargetFolderID(rootFolderID: String, relativeSubpath: String) -> String {
        let components = relativeSubpath.split(separator: "/").map(String.init)
        guard components.count > 1 else { return rootFolderID }
        mirrorFolderLock.lock()
        defer { mirrorFolderLock.unlock() }
        var targetFolderID = rootFolderID
        for dirName in components.dropLast() {
            if let existing = (try? database.listFolders(parentID: targetFolderID))?.first(where: { $0.name == dirName }) {
                targetFolderID = existing.id
            } else if let created = try? database.saveFolder(FolderRecord(name: dirName, parentID: targetFolderID)) {
                targetFolderID = created.id
            }
        }
        return targetFolderID
    }

    private nonisolated func handleMirroredFileUpload(
        localURL: URL,
        rule: MirrorRuleRecord,
        relativeSubpath: String,
        precomputedSHA256: String?
    ) async -> FileRecord? {
        let targetFolderID = ensureMirrorTargetFolderID(rootFolderID: rule.remoteFolderID, relativeSubpath: relativeSubpath)
        let uploaded = try? await transferEngine.uploadFile(
            sourceURL: localURL,
            folderID: targetFolderID,
            keepVersionHistory: rule.keepHistory,
            skipIfUnchanged: true,
            precomputedSHA256: precomputedSHA256,
            priority: .mirror
        )
        scheduleDaemonStateReload()
        return uploaded
    }

    private nonisolated func handleMirroredFileDownload(file: FileRecord, destinationURL: URL) async -> Bool {
        do {
            _ = try await transferEngine.downloadFile(
                fileID: file.id,
                destinationURL: destinationURL,
                priority: .mirror
            )
            scheduleDaemonStateReload()
            return true
        } catch {
            let isMissingKey = (error as? KeychainVaultError) == .keyNotFound
                || (error as? CryptoEngineError) == .authenticationFailed
            if isMissingKey {
                let msg = error.localizedDescription
                await MainActor.run {
                    self.showBanner(msg, isError: true)
                    self.notifyMissingEncryptionKey(message: msg)
                }
            }
            return false
        }
    }

    // MARK: - Settings & System Integration

    private func loadPersistedSettings() {
        if let v = try? database.getSetting(key: "max_concurrent_chunks"), let i = Int(v) {
            maxConcurrentChunks = i
        }
        if let v = try? database.getSetting(key: "max_cache_gb"), let d = Double(v) {
            maxCacheGB = d
        }
        if let v = try? database.getSetting(key: "custom_chunk_limit_gb"), let d = Double(v) {
            customChunkLimitGB = d
        }
        if let v = try? database.getSetting(key: "e2ee_enabled") {
            isE2EEEnabled = (v == "1")
        }
        if let v = try? database.getSetting(key: "encrypt_manifest") {
            isManifestEncryptionEnabled = (v == "1")
        }
        if let v = try? database.getSetting(key: "auto_check_updates") {
            autoCheckUpdates = (v != "0")
        }
        if let v = try? database.getSetting(key: "auto_install_updates") {
            autoInstallUpdates = (v == "1")
        }
        if let savedChatStr = try? database.getSyncState(key: "storage_chat_id"),
           let cid = Int64(savedChatStr), cid != 0 {
            hasSavedSession = true
        }
        reloadStats()
    }

    // MARK: - GitHub Releases Auto-Updater

    public func setAutoCheckUpdates(_ enabled: Bool) {
        autoCheckUpdates = enabled
        try? database.setSetting(key: "auto_check_updates", value: enabled ? "1" : "0")
        if !enabled {
            autoInstallUpdates = false
            try? database.setSetting(key: "auto_install_updates", value: "0")
        }
        Task { [weak self] in
            guard let self else { return }
            if enabled {
                await self.updater.startPeriodicChecks { [weak self] in
                    await self?.checkForUpdates(manual: false)
                }
            } else {
                await self.updater.stopPeriodicChecks()
            }
        }
    }

    public func setAutoInstallUpdates(_ enabled: Bool) {
        autoInstallUpdates = enabled
        try? database.setSetting(key: "auto_install_updates", value: enabled ? "1" : "0")
        if enabled && !autoCheckUpdates {
            setAutoCheckUpdates(true)
        }
    }

    public func checkForUpdates(manual: Bool) async {
        guard !updateState.isBusy else { return }
        if manual {
            updateState = .checking
        }
        let skipped = manual ? nil : (try? database.getSetting(key: "skipped_update_version"))
        do {
            if let found = try await updater.checkForUpdate(skippedVersion: skipped, ignoreCache: manual) {
                updateState = .available(found)
                await updater.postUpdateNotificationIfNeeded(for: found)

                if manual {
                    showUpdateSheet = true
                } else if autoInstallUpdates,
                          found.canAutoInstall,
                          activeTransferCount == 0,
                          !isMaintenanceActive,
                          await updater.canReplaceCurrentBundle {
                    await installAvailableUpdate()
                }
            } else if manual {
                updateState = .upToDate(lastChecked: Date())
                showBanner(L10n.tr("banner.upToDate", config.appVersion))
            } else if case .idle = updateState {
                updateState = .upToDate(lastChecked: Date())
            }
        } catch {
            if manual {
                updateState = .failed(error.localizedDescription)
                showBanner(L10n.tr("banner.updateCheckFailed", error.localizedDescription), isError: true)
            }
        }
    }

    public func installAvailableUpdate() async {
        guard let update = updateState.availableUpdate else { return }
        guard !updateState.isBusy else { return }

        guard update.canAutoInstall else {
            NSWorkspace.shared.open(update.releasePageURL)
            return
        }

        updateState = .downloading(update: update, progress: 0)
        do {
            let stagedApp = try await updater.downloadVerifyAndStageUpdate(
                update,
                onProgress: { [weak self] frac in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.updateState = .downloading(update: update, progress: frac)
                    }
                },
                onStage: { [weak self] stage in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if stage == "verifying" {
                            self.updateState = .verifying(update: update)
                        }
                    }
                }
            )
            updateState = .installing(update: update)

            // 1. Close modal update sheet FIRST — macOS AppKit silently ignores NSApp.terminate(nil)
            //    while any modal sheet is attached to a window!
            showUpdateSheet = false
            for win in NSApp.windows {
                for sheet in win.sheets {
                    win.endSheet(sheet)
                }
                win.orderOut(nil)
            }

            // 2. Cleanly shut down Finder domain, IPC, FSEvents, and TDLib (capped at 1.5s)
            //    BEFORE launching the swap script so the new instance never contends on TDLib locks.
            await runBoundedShutdown(maxMilliseconds: 1500)

            // 3. Launch detached atomic swap & relaunch helper, then exit guaranteed within 0.5s
            try await updater.launchSwapHelperAndPrepareQuit(stagedAppURL: stagedApp)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                Darwin.exit(0)
            }
            NSApp.terminate(nil)
        } catch {
            updateState = .available(update)
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func skipAvailableUpdate() {
        guard let update = updateState.availableUpdate else { return }
        try? database.setSetting(key: "skipped_update_version", value: update.version.description)
        updateState = .upToDate(lastChecked: Date())
        showUpdateSheet = false
    }

    public func openUpdateFromNotification() {
        selectedSettingsTab = .general
        if updateState.availableUpdate != nil {
            showUpdateSheet = true
        }
        bringMainWindowToFront()
    }

    public func openEncryptionSettingsFromNotification() {
        selectedSettingsTab = .security
        bringMainWindowToFront()
    }

    private func notifyMissingEncryptionKey(message: String) {
        let now = Date()
        guard now.timeIntervalSince(lastE2EENotificationAt) > 20 else { return }
        lastE2EENotificationAt = now
        let content = UNMutableNotificationContent()
        content.title = "Folded Cloud · \(L10n.tr("tab.security"))"
        content.body = message
        content.sound = .default
        content.userInfo = ["action": "open_encryption"]
        let req = UNNotificationRequest(identifier: "com.folded.cloud.e2ee.keyneeded", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    private func startPeriodicTempCleanup() {
        tempCleanupTask?.cancel()
        let cache = self.cacheManager
        tempCleanupTask = Task.detached(priority: .background) {
            try? await Task.sleep(for: .seconds(10))
            while !Task.isCancelled {
                _ = await cache.cleanupStaleTempFiles(olderThanSeconds: 3600)
                try? await Task.sleep(for: .seconds(1800))
            }
        }
    }

    public func scheduleSavePerformanceSettings(cacheLimitChanged: Bool = false) {
        perfSaveTask?.cancel()
        perfSaveTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            await self.savePerformanceSettings(cacheLimitChanged: cacheLimitChanged)
        }
    }

    public func savePerformanceSettings(cacheLimitChanged: Bool = true) async {
        let chunks = maxConcurrentChunks
        let cacheGB = maxCacheGB
        let chunkGB = customChunkLimitGB
        let db = self.database

        // Persist settings completely off @MainActor so steppers/pickers never hitch or freeze the UI
        await Task.detached(priority: .utility) {
            try? db.setSetting(key: "max_concurrent_chunks", value: String(chunks))
            try? db.setSetting(key: "max_cache_gb", value: String(cacheGB))
            try? db.setSetting(key: "custom_chunk_limit_gb", value: String(chunkGB))
        }.value

        if cacheLimitChanged {
            await cacheManager.updateMaxCacheBytes(Int64(cacheGB * 1024 * 1024 * 1024))
        }
        await transferEngine.updatePerformanceSettings(
            maxConcurrentChunks: chunks,
            customChunkLimitGB: chunkGB
        )
    }

    public func resetSettingsToDefaults() async {
        maxConcurrentChunks = 3
        maxCacheGB = 10.0
        customChunkLimitGB = (userProfile?.isPremium == true) ? 3.9 : 1.9
        await savePerformanceSettings(cacheLimitChanged: true)
        showBanner(L10n.tr("banner.settingsReset"))
    }

    public func clearLocalCache() async {
        try? await cacheManager.clearAllCache()
        reloadStats()
        showBanner(L10n.tr("banner.cacheCleared"))
    }

    public func syncNow() async {
        isSyncingManifest = true
        defer { isSyncingManifest = false }
        ipcServer?.ensureHostLock()
        await refreshStorageHubHealth()
        if storageHubHealth.isInaccessible {
            showBanner(L10n.tr("banner.channelUnavailable"), isError: true)
            return
        }
        do {
            // Pull FIRST so a fresh/empty local DB NEVER overwrites an existing remote manifest!
            _ = try? await manifestSync.pullManifest(force: true)
            await manifestSync.crawlExternalDocumentsOnce()
            await mirrorEngine.pullCloudUpdatesForAllTwoWayMirrors()

            let snap = try database.exportFullSnapshot()
            if !snap.files.isEmpty || !snap.folders.isEmpty || !snap.notes.isEmpty {
                try await manifestSync.pushManifestNow()
            }

            await registrar.ensureConnected()
            await registrar.signalChanges()
            reloadDaemonState()
            prefetchCloudThumbnails()
            showBanner(L10n.tr("banner.syncCompleted"))
        } catch {
            showBanner(error.localizedDescription, isError: true)
        }
    }

    public func revealInFinder() async {
        await registrar.revealInFinder()
    }

    public func reregisterFileProvider() async {
        do {
            ipcServer?.ensureHostLock()
            try await registrar.resetAndRegisterDomain()
            await refreshFileProviderStatus()
            if fileProviderStatus == .enabled {
                await registrar.signalChanges()
                showBanner(L10n.tr("banner.driveReconnected"))
            } else {
                showBanner(L10n.tr("banner.enableExtensionInSettings"))
            }
        } catch {
            showBanner(L10n.tr("banner.driveConnectError", error.localizedDescription), isError: true)
        }
    }

    public func refreshAutostartState() {
        let state = AutostartManager.shared.currentState()
        autostartEnabled = state.enabled
        autostartRequiresApproval = state.requiresApproval
    }

    public func setAutostart(_ enabled: Bool) {
        do {
            if enabled {
                try AutostartManager.shared.enable()
            } else {
                try AutostartManager.shared.disable()
            }
            refreshAutostartState()
            if enabled && autostartRequiresApproval {
                showBanner(L10n.tr("banner.loginItemApprove"))
            }
        } catch {
            refreshAutostartState()
            showBanner(L10n.tr("banner.loginItemError", error.localizedDescription), isError: true)
        }
    }

    public func showBanner(_ message: String, isError: Bool = false) {
        bannerMessage = message
        bannerIsError = isError
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if self?.bannerMessage == message {
                self?.bannerMessage = nil
            }
        }
    }
}
