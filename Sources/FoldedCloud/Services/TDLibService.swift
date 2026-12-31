import AppKit
import FoldedCore
import Foundation
import Network
@preconcurrency import TDLibKit

public struct TelegramDocumentMessage: Sendable {
    public let chatID: Int64
    public let messageID: Int64
    public let date: Int
    public let fileName: String
    public let mimeType: String
    public let remoteFileID: String
    public let fileSize: Int64
    public let caption: String
}

public struct TelegramUserProfile: Sendable, Equatable {
    public let userID: Int64
    public let firstName: String
    public let lastName: String
    public let username: String?
    public let phoneNumber: String
    public let isPremium: Bool

    public var displayName: String {
        [firstName, lastName].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

public struct TelegramChannelInfo: Sendable, Identifiable, Hashable {
    public let id: Int64
    public let title: String
}

public enum TelegramAuthState: Sendable, Equatable {
    case idle
    case waitingPhoneNumber
    case waitingQRCode(link: String)
    case waitingCode(phoneHint: String?)
    case waitingPassword(hint: String)
    case confirmingSignIn
    case ready(TelegramUserProfile)
    case closed
    case error(String)
}

public struct UploadedDocumentInfo: Sendable {
    public let chatID: Int64
    public let messageID: Int64
    public let remoteFileID: String
    public let fileSize: Int64
}

public enum TDLibServiceError: Swift.Error, LocalizedError, Sendable {
    case notStarted
    case missingCredentials
    case uploadFailed(String)
    case downloadFailed(String)
    case messageHasNoDocument
    case cancelled
    case telegram(code: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .notStarted: return L10n.tr("td.err.notStarted")
        case .missingCredentials: return L10n.tr("td.err.missingCredentials")
        case .uploadFailed(let m): return L10n.tr("td.err.uploadFailed", m)
        case .downloadFailed(let m): return L10n.tr("td.err.downloadFailed", m)
        case .messageHasNoDocument: return L10n.tr("td.err.noDocument")
        case .cancelled: return L10n.tr("error.cancelled")
        case .telegram(let code, let msg):
            if msg.contains("PHONE_NUMBER_INVALID") {
                return L10n.tr("td.err.invalidPhone")
            }
            if msg.contains("PHONE_CODE_INVALID") {
                return L10n.tr("td.err.invalidCode")
            }
            if msg.contains("PHONE_CODE_EXPIRED") {
                return L10n.tr("td.err.codeExpired")
            }
            if msg.contains("PASSWORD_HASH_INVALID") {
                return L10n.tr("td.err.invalidPassword")
            }
            if msg.contains("FLOOD_WAIT") {
                return L10n.tr("td.err.floodWait", msg)
            }
            if msg.contains("PHONE_NUMBER_BANNED") {
                return L10n.tr("td.err.phoneBanned")
            }
            if msg.contains("CHANNELS_TOO_MUCH") || msg.contains("USER_CHANNELS_TOO_MUCH") {
                return L10n.tr("td.err.channelsLimit")
            }
            if msg.contains("CHANNEL_PRIVATE") || msg.contains("CHANNEL_INVALID") || msg.contains("CHAT_ID_INVALID") || msg.contains("CHAT_WRITE_FORBIDDEN") {
                return L10n.tr("td.err.channelDeleted")
            }
            return "Telegram (\(code)): \(msg)"
        }
    }

    public static func wrap(_ error: Swift.Error) -> Swift.Error {
        if let tdErr = error as? TDLibKit.Error {
            return TDLibServiceError.telegram(code: tdErr.code, message: tdErr.message)
        }
        return error
    }
}

public actor TDLibService {
    private let paths: AppPaths
    private var manager: TDLibClientManager?
    private var client: TDLibClient?
    private var apiID: Int = 0
    private var apiHash: String = ""

    private var currentAuthState: TelegramAuthState = .idle
    private var authContinuations: [UUID: AsyncStream<TelegramAuthState>.Continuation] = [:]
    private var isRequestingQR: Bool = false
    private var isResettingClient: Bool = false
    private var didCloseDuringReset: Bool = false
    private var isShutDown: Bool = false
    private var waitPhoneContinuations: [CheckedContinuation<Void, Never>] = []
    private var waitClosedContinuations: [CheckedContinuation<Void, Never>] = []

    // Pending message sends keyed by temporary local message ID
    private var sendWaiters: [Int64: CheckedContinuation<Message, Swift.Error>] = [:]
    // Live file upload/download progress observers keyed by TDLib local file.id
    private var fileUpdateWaiters: [Int: [UUID: @Sendable (TDLibKit.File) -> Void]] = [:]

    // Active storage hub tracking (kept open via `openChat` so TDLib delivers live channel updates!)
    private var activeStorageChatID: Int64?
    private var monitoredSupergroupID: Int64?
    private var onStorageSupergroupChanged: (@Sendable () -> Void)?
    private var onStorageRemoteActivity: (@Sendable () -> Void)?
    // Message IDs sent by this Mac so we don't trigger redundant remote-pull loops on our own uploads
    private var ownSentMessageIDs: Set<Int64> = []

    private var pathMonitor: NWPathMonitor?

    public init(paths: AppPaths) {
        self.paths = paths
    }

    public func authState() -> TelegramAuthState {
        currentAuthState
    }

    public func authStateStream() -> AsyncStream<TelegramAuthState> {
        let id = UUID()
        return AsyncStream { continuation in
            continuation.yield(currentAuthState)
            authContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeAuthContinuation(id: id) }
            }
        }
    }

    private func removeAuthContinuation(id: UUID) {
        authContinuations.removeValue(forKey: id)
    }

    private func publishAuthState(_ state: TelegramAuthState) {
        currentAuthState = state
        for (_, cont) in authContinuations {
            cont.yield(state)
        }
    }

    // MARK: - Lifecycle

    public func start(apiID: Int, apiHash: String) async throws {
        guard apiID > 0, !apiHash.isEmpty else {
            publishAuthState(.error(TDLibServiceError.missingCredentials.localizedDescription))
            throw TDLibServiceError.missingCredentials
        }
        guard client == nil else { return }

        self.apiID = apiID
        self.apiHash = apiHash
        try paths.ensureDirectoriesExist()

        let mgr = TDLibClientManager()
        self.manager = mgr
        createManagedClient(using: mgr)
        startNetworkMonitoring()
    }

    private func createManagedClient(using mgr: TDLibClientManager) {
        let tdClient = mgr.createClient { [weak self] data, client in
            guard let self else { return }
            do {
                let update = try client.decoder.decode(Update.self, from: data)
                Task {
                    await self.handleUpdate(update)
                }
            } catch {
                // Ignore unrecognized/auxiliary updates
            }
        }
        self.client = tdClient
        Task {
            _ = try? await tdClient.setLogVerbosityLevel(newVerbosityLevel: 1)
        }
    }

    public func shutdown() async {
        guard !isShutDown else { return }
        isShutDown = true

        pathMonitor?.cancel()
        pathMonitor = nil
        fileUpdateWaiters.removeAll()
        authContinuations.removeAll()

        // Resume any pending continuations so nothing hangs during teardown
        for (_, cont) in sendWaiters {
            cont.resume(throwing: CancellationError())
        }
        sendWaiters.removeAll()

        if let mgr = self.manager {
            // Ask every active TDLib client to close cleanly (flushes SQLite DB)
            for activeClient in mgr.clients.values {
                try? activeClient.close(completion: { _ in })
            }

            // Wait cooperatively up to 800ms for TDLib to emit authorizationStateClosed.
            // IMPORTANT: Never call mgr.closeClients() directly — TDLibKit's closeClients()
            // uses an infinite busy-wait `while (!clients.isEmpty) {}` that deadlocks on deinit
            // or if a stale client ID never emits authorizationStateClosed.
            let deadline = ContinuousClock.now + .milliseconds(800)
            while !mgr.clients.isEmpty && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(25))
            }

            // Drain any remaining entries BEFORE dropping `manager`, so TDLibClientManager.deinit
            // sees an empty dictionary and never enters its blocking spin-loop.
            for key in mgr.clients.keys {
                mgr.clients.removeValue(forKey: key)
            }
        }

        client = nil
        manager = nil
    }

    private func startNetworkMonitoring() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let netType: NetworkType
            if path.status != .satisfied {
                netType = .networkTypeNone
            } else if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) {
                netType = .networkTypeWiFi
            } else if path.usesInterfaceType(.cellular) {
                netType = .networkTypeMobile
            } else {
                netType = .networkTypeOther
            }
            Task {
                await self.updateNetworkType(netType)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.folded.cloud.network", qos: .utility))
        self.pathMonitor = monitor
    }

    private func updateNetworkType(_ type: NetworkType) async {
        guard let client else { return }
        _ = try? await client.setNetworkType(type: type)
    }

    // MARK: - Update Dispatch

    private func handleUpdate(_ update: Update) async {
        switch update {
        case .updateAuthorizationState(let stateUpdate):
            await handleAuthorizationState(stateUpdate.authorizationState)
        case .updateFile(let fileUpdate):
            if let observers = fileUpdateWaiters[fileUpdate.file.id] {
                for (_, cb) in observers {
                    cb(fileUpdate.file)
                }
            }
        case .updateMessageSendSucceeded(let succeeded):
            if let waiter = sendWaiters.removeValue(forKey: succeeded.oldMessageId) {
                waiter.resume(returning: succeeded.message)
            }
        case .updateMessageSendFailed(let failed):
            if let waiter = sendWaiters.removeValue(forKey: failed.oldMessageId) {
                waiter.resume(throwing: TDLibServiceError.uploadFailed("\(failed.error.code): \(failed.error.message)"))
            }
        case .updateSupergroup(let sgUpdate):
            if let monitored = monitoredSupergroupID, sgUpdate.supergroup.id == monitored {
                onStorageSupergroupChanged?()
            }
        case .updateSupergroupFullInfo(let infoUpdate):
            if let monitored = monitoredSupergroupID, infoUpdate.supergroupId == monitored {
                onStorageSupergroupChanged?()
            }
        case .updateNewMessage(let msgUpdate):
            let msg = msgUpdate.message
            if let active = activeStorageChatID,
               msg.chatId == active,
               msg.sendingState == nil,
               !ownSentMessageIDs.contains(msg.id) {
                onStorageRemoteActivity?()
            }
        default:
            break
        }
    }

    private func handleAuthorizationState(_ state: AuthorizationState) async {
        guard let client else { return }
        switch state {
        case .authorizationStateWaitTdlibParameters:
            do {
                let dbDir = paths.tdlibDirectory.appendingPathComponent("db").path
                let filesDir = paths.tdlibDirectory.appendingPathComponent("files").path
                let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
                _ = try await client.setTdlibParameters(
                    apiHash: apiHash,
                    apiId: apiID,
                    applicationVersion: "2.0.0",
                    databaseDirectory: dbDir,
                    databaseEncryptionKey: Data(),
                    deviceModel: "MacBook",
                    filesDirectory: filesDir,
                    systemLanguageCode: Locale.current.language.languageCode?.identifier ?? "en",
                    systemVersion: osVersion,
                    useChatInfoDatabase: true,
                    useFileDatabase: true,
                    useMessageDatabase: true,
                    useSecretChats: false,
                    useTestDc: false
                )
            } catch {
                publishAuthState(.error(error.localizedDescription))
            }

        case .authorizationStateWaitPhoneNumber:
            isRequestingQR = false
            publishAuthState(.waitingPhoneNumber)
            let waiters = waitPhoneContinuations
            waitPhoneContinuations.removeAll()
            for w in waiters { w.resume() }

        case .authorizationStateWaitOtherDeviceConfirmation(let info):
            isRequestingQR = false
            publishAuthState(.waitingQRCode(link: info.link))

        case .authorizationStateWaitCode(let info):
            isRequestingQR = false
            publishAuthState(.waitingCode(phoneHint: info.codeInfo.phoneNumber))

        case .authorizationStateWaitPassword(let info):
            isRequestingQR = false
            publishAuthState(.waitingPassword(hint: info.passwordHint))

        case .authorizationStateReady:
            isRequestingQR = false
            // Immediately signal UI that QR/password was accepted while loading profile & chats
            publishAuthState(.confirmingSignIn)
            do {
                let me = try await client.getMe()
                let profile = TelegramUserProfile(
                    userID: me.id,
                    firstName: me.firstName,
                    lastName: me.lastName,
                    username: me.usernames?.editableUsername,
                    phoneNumber: me.phoneNumber,
                    isPremium: me.isPremium
                )
                publishAuthState(.ready(profile))
            } catch {
                publishAuthState(.error(TDLibServiceError.wrap(error).localizedDescription))
            }

        case .authorizationStateClosed:
            isRequestingQR = false
            didCloseDuringReset = true
            let closedWaiters = waitClosedContinuations
            waitClosedContinuations.removeAll()
            for w in closedWaiters { w.resume() }

            if isResettingClient {
                return
            }
            publishAuthState(.closed)

        default:
            break
        }
    }

    // MARK: - Auth Actions

    public func requestQRCodeLogin() async throws {
        guard let client else { throw TDLibServiceError.notStarted }
        if case .waitingQRCode = currentAuthState { return }
        if isRequestingQR || isResettingClient { return }
        isRequestingQR = true
        defer { isRequestingQR = false }
        do {
            _ = try await client.requestQrCodeAuthentication(otherUserIds: [])
        } catch {
            if let tdErr = error as? TDLibKit.Error,
               tdErr.message.contains("Another authorization query has started") {
                // Benign race when an auth transition is already delivering an update
                return
            }
            throw TDLibServiceError.wrap(error)
        }
    }

    /// TDLib does not allow `setAuthenticationPhoneNumber` directly from `authorizationStateWaitOtherDeviceConfirmation`.
    /// This cleanly resets the unauthenticated TDLib session back to `authorizationStateWaitPhoneNumber`.
    public func resetToPhoneLogin() async throws {
        if case .waitingPhoneNumber = currentAuthState { return }
        guard let client, let manager else { throw TDLibServiceError.notStarted }
        guard !isResettingClient else {
            await withCheckedContinuation { cont in
                waitPhoneContinuations.append(cont)
            }
            return
        }

        isResettingClient = true
        didCloseDuringReset = false
        defer { isResettingClient = false }

        // Close & reset unauthenticated session cleanly
        _ = try? await client.logOut()
        if !didCloseDuringReset {
            await withCheckedContinuation { cont in
                if didCloseDuringReset {
                    cont.resume()
                } else {
                    waitClosedContinuations.append(cont)
                }
            }
        }

        self.client = nil
        currentAuthState = .idle
        createManagedClient(using: manager)

        await withCheckedContinuation { cont in
            if case .waitingPhoneNumber = currentAuthState {
                cont.resume()
            } else {
                waitPhoneContinuations.append(cont)
            }
        }
    }

    public func submitPhoneNumber(_ phone: String) async throws {
        if case .waitingQRCode = currentAuthState {
            try await resetToPhoneLogin()
        }
        guard let client else { throw TDLibServiceError.notStarted }
        do {
            _ = try await client.setAuthenticationPhoneNumber(phoneNumber: phone, settings: nil)
        } catch {
            if let tdErr = error as? TDLibKit.Error,
               tdErr.message.contains("Another authorization query has started") {
                return
            }
            throw TDLibServiceError.wrap(error)
        }
    }

    public func submitAuthCode(_ code: String) async throws {
        guard let client else { throw TDLibServiceError.notStarted }
        do {
            _ = try await client.checkAuthenticationCode(code: code)
        } catch {
            throw TDLibServiceError.wrap(error)
        }
    }

    public func submitPassword(_ password: String) async throws {
        guard let client else { throw TDLibServiceError.notStarted }
        do {
            _ = try await client.checkAuthenticationPassword(password: password)
        } catch {
            throw TDLibServiceError.wrap(error)
        }
    }

    public func logout() async throws {
        try await resetToPhoneLogin()
    }

    /// Bulletproof full logout: attempts TDLib server logout with timeout, wipes local TDLib DB,
    /// and boots a clean client ready for a new login (never gets stuck even offline).
    public func fullLogoutAndReset() async {
        guard let manager else {
            publishAuthState(.waitingPhoneNumber)
            return
        }

        isResettingClient = true
        didCloseDuringReset = false
        defer { isResettingClient = false }

        if let currentClient = self.client {
            _ = try? await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    _ = try? await currentClient.logOut()
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(3))
                }
                _ = try await group.next()
                group.cancelAll()
            }
            if !didCloseDuringReset {
                _ = try? await currentClient.close()
                try? await Task.sleep(for: .milliseconds(400))
            }
            // Ensure no stale client ID lingers in TDLibClientManager.clients
            manager.clients.removeValue(forKey: currentClient.id)
        }

        self.client = nil
        try? FileManager.default.removeItem(at: paths.tdlibDirectory)
        try? paths.ensureDirectoriesExist()

        currentAuthState = .idle
        createManagedClient(using: manager)

        // Wait up to 3 seconds for TDLib to report WaitPhoneNumber, then ensure UI transitions
        let reachedWaitPhone = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await self.waitForWaitPhoneNumber()
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !reachedWaitPhone {
            publishAuthState(.waitingPhoneNumber)
        }
    }

    private func waitForWaitPhoneNumber() async {
        await withCheckedContinuation { cont in
            if case .waitingPhoneNumber = currentAuthState {
                cont.resume()
            } else {
                waitPhoneContinuations.append(cont)
            }
        }
    }

    // MARK: - Storage Hubs & Chats

    public func getSavedMessagesChatID() async throws -> Int64 {
        guard let client else { throw TDLibServiceError.notStarted }
        let me = try await client.getMe()
        let chat = try await client.createPrivateChat(force: false, userId: me.id)
        return chat.id
    }

    /// Opens and subscribes to the active Storage Hub chat (critical for Telegram channels/supergroups,
    /// because TDLib only delivers live `updateNewMessage` updates and hydrates history reliably while a channel is open).
    public func setActiveStorageChat(
        chatID: Int64,
        onHealthChange: @escaping @Sendable () -> Void,
        onRemoteActivity: @escaping @Sendable () -> Void
    ) async {
        if let prev = activeStorageChatID, prev != chatID, let client {
            _ = try? await client.closeChat(chatId: prev)
        }
        self.activeStorageChatID = chatID
        self.onStorageSupergroupChanged = onHealthChange
        self.onStorageRemoteActivity = onRemoteActivity
        self.ownSentMessageIDs.removeAll()

        guard let client, chatID != 0 else {
            self.monitoredSupergroupID = nil
            return
        }
        if let chat = try? await client.getChat(chatId: chatID),
           case .chatTypeSupergroup(let sg) = chat.type {
            self.monitoredSupergroupID = sg.supergroupId
        } else {
            self.monitoredSupergroupID = nil
        }
        _ = try? await client.openChat(chatId: chatID)
    }

    public func clearActiveStorageChat() async {
        if let prev = activeStorageChatID, let client {
            _ = try? await client.closeChat(chatId: prev)
        }
        activeStorageChatID = nil
        monitoredSupergroupID = nil
        onStorageSupergroupChanged = nil
        onStorageRemoteActivity = nil
        ownSentMessageIDs.removeAll()
    }

    /// Lists ONLY strictly private, owner-created channels with ZERO other subscribers (`memberCount <= 1`),
    /// no public username, and no linked discussion group.
    public func listUserChannels() async throws -> [TelegramChannelInfo] {
        guard let client else { throw TDLibServiceError.notStarted }
        // Trigger TDLib to load chat list pages from server on fresh logins (404 means all loaded)
        _ = try? await client.loadChats(chatList: .chatListMain, limit: 200)
        _ = try? await client.loadChats(chatList: .chatListArchive, limit: 100)

        var seenChatIDs = Set<Int64>()
        var allChatIDs: [Int64] = []
        for list in [ChatList.chatListMain, ChatList.chatListArchive] {
            if let chats = try? await client.getChats(chatList: list, limit: 200) {
                for cid in chats.chatIds where seenChatIDs.insert(cid).inserted {
                    allChatIDs.append(cid)
                }
            }
        }

        var result: [TelegramChannelInfo] = []
        for chatID in allChatIDs {
            guard let chat = try? await client.getChat(chatId: chatID),
                  case .chatTypeSupergroup(let sgType) = chat.type,
                  sgType.isChannel else {
                continue
            }
            guard let sg = try? await client.getSupergroup(supergroupId: sgType.supergroupId) else {
                continue
            }
            let isCreatorMember: Bool = {
                if case .chatMemberStatusCreator(let creator) = sg.status {
                    return creator.isMember
                }
                return false
            }()
            guard isCreatorMember else { continue }
            let hasPublicUsername = !(sg.usernames?.activeUsernames ?? []).isEmpty
            guard !hasPublicUsername, !sg.hasLinkedChat else { continue }

            // Fetch authoritative subscriber count from SupergroupFullInfo
            let fullInfo = try? await client.getSupergroupFullInfo(supergroupId: sgType.supergroupId)
            let count = fullInfo?.memberCount ?? sg.memberCount
            let candidate = StorageChannelCandidate(
                id: chat.id,
                title: chat.title,
                isChannel: sg.isChannel,
                isCreatorAndMember: isCreatorMember,
                hasPublicUsername: hasPublicUsername,
                hasLinkedChat: sg.hasLinkedChat,
                memberCount: count
            )
            if StorageHubPolicy.isEligiblePrivateSoloChannel(candidate) {
                result.append(TelegramChannelInfo(id: chat.id, title: chat.title))
            }
        }
        return result.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    /// Server-side validation before attaching an existing channel as Storage Hub.
    public func validatePrivateSoloChannel(chatID: Int64) async throws -> TelegramChannelInfo {
        guard let client else { throw TDLibServiceError.notStarted }
        let chat = try await client.getChat(chatId: chatID)
        guard case .chatTypeSupergroup(let sgType) = chat.type, sgType.isChannel else {
            throw TDLibServiceError.uploadFailed(L10n.tr("td.err.notAChannel"))
        }
        let sg = try await client.getSupergroup(supergroupId: sgType.supergroupId)
        let isCreatorMember: Bool = {
            if case .chatMemberStatusCreator(let creator) = sg.status { return creator.isMember }
            return false
        }()
        let activeUsername = sg.usernames?.activeUsernames.first
        let fullInfo = try? await client.getSupergroupFullInfo(supergroupId: sgType.supergroupId)
        let count = fullInfo?.memberCount ?? sg.memberCount

        let candidate = StorageChannelCandidate(
            id: chat.id,
            title: chat.title,
            isChannel: sg.isChannel,
            isCreatorAndMember: isCreatorMember,
            hasPublicUsername: (activeUsername?.isEmpty == false),
            hasLinkedChat: sg.hasLinkedChat,
            memberCount: count
        )
        guard StorageHubPolicy.isEligiblePrivateSoloChannel(candidate) else {
            if !isCreatorMember {
                throw TDLibServiceError.uploadFailed(L10n.tr("td.err.notChannelCreator"))
            }
            if activeUsername?.isEmpty == false {
                throw TDLibServiceError.uploadFailed(L10n.tr("td.err.publicChannel", activeUsername!))
            }
            if count == 0 {
                throw TDLibServiceError.uploadFailed(L10n.tr("td.err.unknownMemberCount"))
            }
            if count > 1 || sg.hasLinkedChat {
                throw TDLibServiceError.uploadFailed(L10n.tr("td.err.extraMembers", Int64(count)))
            }
            throw TDLibServiceError.uploadFailed(L10n.tr("td.err.notPrivateChannel"))
        }
        return TelegramChannelInfo(id: chat.id, title: chat.title)
    }

    /// Audits the active storage hub for deletion, loss of ownership, public link, or unauthorized subscribers.
    public func inspectStorageHubHealth(chatID: Int64) async -> StorageHubHealth {
        guard let client, chatID != 0 else { return .unknown }
        if let savedID = try? await getSavedMessagesChatID(), chatID == savedID {
            self.monitoredSupergroupID = nil
            return .healthy(title: L10n.tr("hub.savedMessages"), isSavedMessages: true)
        }
        do {
            let chat = try await client.getChat(chatId: chatID)
            guard case .chatTypeSupergroup(let sgType) = chat.type else {
                return .healthy(title: chat.title, isSavedMessages: false)
            }
            self.monitoredSupergroupID = sgType.supergroupId
            let sg = try await client.getSupergroup(supergroupId: sgType.supergroupId)
            let isCreatorMember: Bool = {
                if case .chatMemberStatusCreator(let creator) = sg.status { return creator.isMember }
                return false
            }()
            let fullInfo = try? await client.getSupergroupFullInfo(supergroupId: sgType.supergroupId)
            let memberCount = fullInfo?.memberCount ?? sg.memberCount
            let activeUsername = sg.usernames?.activeUsernames.first
            return StorageHubPolicy.evaluateChannelHealth(
                title: chat.title,
                isCreatorAndMember: isCreatorMember,
                activeUsername: activeUsername,
                hasLinkedChat: sg.hasLinkedChat,
                memberCount: memberCount
            )
        } catch {
            return .channelDeletedOrInaccessible(title: nil)
        }
    }

    public func createStorageChannel(title: String = "Folded Cloud Storage") async throws -> TelegramChannelInfo {
        guard let client else { throw TDLibServiceError.notStarted }
        do {
            let chat = try await client.createNewSupergroupChat(
                description: "Folded Cloud private encrypted storage hub",
                forImport: false,
                isChannel: true,
                isForum: false,
                location: nil,
                messageAutoDeleteTime: 0,
                title: title
            )
            return TelegramChannelInfo(id: chat.id, title: chat.title)
        } catch {
            throw TDLibServiceError.wrap(error)
        }
    }

    // MARK: - File Upload / Download

    public func uploadDocument(
        chatID: Int64,
        localURL: URL,
        caption: String = "",
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> UploadedDocumentInfo {
        guard let client else { throw TDLibServiceError.notStarted }

        let captionText: FormattedText? = caption.isEmpty ? nil : FormattedText(entities: [], text: caption)
        let inputDoc = InputDocument(
            disableContentTypeDetection: true,
            document: .inputFileLocal(InputFileLocal(path: localURL.path)),
            thumbnail: nil
        )
        let content = InputMessageContent.inputMessageDocument(
            InputMessageDocument(caption: captionText, document: inputDoc)
        )

        let tempMessage = try await client.sendMessage(
            chatId: chatID,
            inputMessageContent: content,
            options: nil,
            replyMarkup: nil,
            replyTo: nil,
            topicId: nil
        )

        // Attach upload progress listener if we have a local TDLib file ID
        let observerID = UUID()
        var trackedFileID: Int?
        if case .messageDocument(let docMsg) = tempMessage.content {
            let fid = docMsg.document.document.id
            trackedFileID = fid
            if let onProgress {
                addFileObserver(fileID: fid, id: observerID) { file in
                    let total = max(file.size, file.expectedSize)
                    onProgress(file.remote.uploadedSize, total)
                }
            }
        }
        defer {
            if let trackedFileID {
                removeFileObserver(fileID: trackedFileID, id: observerID)
            }
        }

        // Wait for TDLib to finish uploading and confirm permanent message ID (supports instant Task cancellation)
        let finalMessage: Message
        if case .messageSendingStatePending = tempMessage.sendingState {
            let pendingID = tempMessage.id
            finalMessage = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    sendWaiters[pendingID] = continuation
                }
            } onCancel: {
                Task {
                    await self.cancelPendingSend(tempMessageID: pendingID, chatID: chatID)
                }
            }
        } else {
            finalMessage = tempMessage
        }

        guard case .messageDocument(let finalDoc) = finalMessage.content else {
            throw TDLibServiceError.messageHasNoDocument
        }
        recordOwnSentMessageID(finalMessage.id)
        let f = finalDoc.document.document
        return UploadedDocumentInfo(
            chatID: finalMessage.chatId,
            messageID: finalMessage.id,
            remoteFileID: f.remote.id,
            fileSize: max(f.size, f.expectedSize)
        )
    }

    private func cancelPendingSend(tempMessageID: Int64, chatID: Int64) async {
        if let waiter = sendWaiters.removeValue(forKey: tempMessageID) {
            waiter.resume(throwing: CancellationError())
        }
        if let client {
            _ = try? await client.deleteMessages(chatId: chatID, messageIds: [tempMessageID], revoke: true)
        }
    }

    private func fetchMessageWithLegacyFallback(chatID: Int64, messageID: Int64) async throws -> Message {
        guard let client else { throw TDLibServiceError.notStarted }
        do {
            return try await client.getMessage(chatId: chatID, messageId: messageID)
        } catch {
            // Backward compatibility: if a legacy v1 record stored an unshifted MTProto 32-bit message_id,
            // automatically retry with TDLib's shifted ID (`mtprotoID << 20`).
            if messageID > 0 && messageID <= Int64(Int32.max) && (messageID & 0xFFFFF) != 0 {
                return try await client.getMessage(chatId: chatID, messageId: messageID << 20)
            }
            throw error
        }
    }

    /// Resolves a TDLib `File` via `getMessage` FIRST so TDLib always binds `file.id` to `(chatID, messageID)`
    /// with a fresh `file_reference` (preventing stuck 0% downloads after re-login or manifest import).
    /// Falls back to `getRemoteFile` only if `getMessage` fails.
    private func resolveTDFile(chatID: Int64, messageID: Int64, remoteFileID: String?) async throws -> TDLibKit.File {
        guard let client else { throw TDLibServiceError.notStarted }
        if let message = try? await fetchMessageWithLegacyFallback(chatID: chatID, messageID: messageID) {
            switch message.content {
            case .messageDocument(let docMsg):
                return docMsg.document.document
            case .messageVideo(let vidMsg):
                return vidMsg.video.video
            case .messageAudio(let audMsg):
                return audMsg.audio.audio
            case .messageAnimation(let animMsg):
                return animMsg.animation.animation
            case .messageVoiceNote(let voiceMsg):
                return voiceMsg.voiceNote.voice
            case .messageSticker(let stickerMsg):
                return stickerMsg.sticker.sticker
            case .messagePhoto(let photoMsg):
                if let best = photoMsg.photo.sizes.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
                    return best.photo
                }
            default:
                break
            }
        }
        if let remoteFileID, !remoteFileID.isEmpty,
           let file = try? await client.getRemoteFile(fileType: nil, remoteFileId: remoteFileID) {
            return file
        }
        throw TDLibServiceError.messageHasNoDocument
    }

    /// Releases TDLib's local downloaded copy of a chunk once Folded Cloud has appended/reassembled it,
    /// preventing duplicate multi-gigabyte raw chunks from filling the user's SSD.
    public func deleteDownloadedFile(chatID: Int64, messageID: Int64, remoteFileID: String?) async {
        guard let client else { return }
        if let file = try? await resolveTDFile(chatID: chatID, messageID: messageID, remoteFileID: remoteFileID) {
            _ = try? await client.deleteFile(fileId: file.id)
        }
    }

    public func downloadDocument(
        chatID: Int64,
        messageID: Int64,
        remoteFileID: String?,
        priority: Int = 16,
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> URL {
        guard let client else { throw TDLibServiceError.notStarted }
        try Task.checkCancellation()
        let file = try await resolveTDFile(chatID: chatID, messageID: messageID, remoteFileID: remoteFileID)
        try Task.checkCancellation()

        if file.local.isDownloadingCompleted, !file.local.path.isEmpty,
           FileManager.default.fileExists(atPath: file.local.path) {
            let total = max(file.size, file.expectedSize)
            onProgress?(total, total)
            return URL(fileURLWithPath: file.local.path)
        }

        let observerID = UUID()
        let fileID = file.id

        // Shared single-resume gate so `onCancel` wakes the continuation IMMEDIATELY (< 10ms)
        final class ContinuationGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<URL, Swift.Error>?
            private var pendingResult: Result<URL, Swift.Error>?
            private var finished = false

            func attach(_ cont: CheckedContinuation<URL, Swift.Error>) {
                let toDeliver: Result<URL, Swift.Error>? = lock.withLock {
                    if let pending = pendingResult {
                        pendingResult = nil
                        finished = true
                        return pending
                    }
                    continuation = cont
                    return nil
                }
                if let toDeliver {
                    cont.resume(with: toDeliver)
                }
            }

            func resolve(_ result: Result<URL, Swift.Error>) -> Bool {
                let cont: CheckedContinuation<URL, Swift.Error>? = lock.withLock {
                    guard !finished else { return nil }
                    finished = true
                    if let c = continuation {
                        continuation = nil
                        return c
                    } else {
                        pendingResult = result
                        return nil
                    }
                }
                cont?.resume(with: result)
                return cont != nil
            }
        }

        let gate = ContinuationGate()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Swift.Error>) in
                gate.attach(continuation)

                self.addFileObserver(fileID: fileID, id: observerID) { updated in
                    let total = max(updated.size, updated.expectedSize)
                    onProgress?(updated.local.downloadedSize, total)
                    if updated.local.isDownloadingCompleted, !updated.local.path.isEmpty {
                        if gate.resolve(.success(URL(fileURLWithPath: updated.local.path))) {
                            Task { await self.removeFileObserver(fileID: fileID, id: observerID) }
                        }
                    }
                }

                Task {
                    do {
                        try Task.checkCancellation()
                        let initial = try await client.downloadFile(
                            fileId: fileID,
                            limit: 0,
                            offset: 0,
                            priority: priority,
                            synchronous: false
                        )
                        if initial.local.isDownloadingCompleted, !initial.local.path.isEmpty {
                            if gate.resolve(.success(URL(fileURLWithPath: initial.local.path))) {
                                self.removeFileObserver(fileID: fileID, id: observerID)
                            }
                        }
                    } catch {
                        if gate.resolve(.failure(error)) {
                            self.removeFileObserver(fileID: fileID, id: observerID)
                        }
                    }
                }
            }
        } onCancel: {
            _ = gate.resolve(.failure(CancellationError()))
            Task {
                await self.removeFileObserver(fileID: fileID, id: observerID)
                _ = try? await client.cancelDownloadFile(fileId: fileID, onlyIfPending: false)
            }
        }
    }

    /// Resolves the authoritative byte size of a Telegram file from TDLib.
    public func resolveFileSize(
        chatID: Int64,
        messageID: Int64,
        remoteFileID: String?
    ) async throws -> Int64 {
        let file = try await resolveTDFile(chatID: chatID, messageID: messageID, remoteFileID: remoteFileID)
        return max(file.size, file.expectedSize)
    }

    /// Downloads only the tiny embedded Telegram thumbnail (typically 5–25 KB) for a photo, video,
    /// document, or audio message — WITHOUT downloading the full media file!
    public func downloadMessageThumbnail(chatID: Int64, messageID: Int64) async -> Data? {
        guard let client else { return nil }
        guard let message = try? await fetchMessageWithLegacyFallback(chatID: chatID, messageID: messageID) else {
            return nil
        }

        var thumbFile: TDLibKit.File?
        var miniThumbData: Data?

        switch message.content {
        case .messageVideo(let v):
            thumbFile = v.video.thumbnail?.file
            miniThumbData = v.video.minithumbnail?.data
        case .messagePhoto(let p):
            // Pick a crisp medium-sized preview (~320px), falling back to smallest available
            let sorted = p.photo.sizes.sorted { ($0.width * $0.height) < ($1.width * $1.height) }
            thumbFile = (sorted.first(where: { $0.width >= 240 }) ?? sorted.last)?.photo
            miniThumbData = p.photo.minithumbnail?.data
        case .messageDocument(let d):
            thumbFile = d.document.thumbnail?.file
            miniThumbData = d.document.minithumbnail?.data
        case .messageAudio(let a):
            thumbFile = a.audio.albumCoverThumbnail?.file
            miniThumbData = a.audio.albumCoverMinithumbnail?.data
        default:
            return nil
        }

        if let thumbFile {
            if thumbFile.local.isDownloadingCompleted,
               !thumbFile.local.path.isEmpty,
               let data = try? Data(contentsOf: URL(fileURLWithPath: thumbFile.local.path)),
               !data.isEmpty {
                return data
            }
            if let downloaded = try? await client.downloadFile(
                fileId: thumbFile.id,
                limit: 0,
                offset: 0,
                priority: 12,
                synchronous: true
            ),
               !downloaded.local.path.isEmpty,
               let data = try? Data(contentsOf: URL(fileURLWithPath: downloaded.local.path)),
               !data.isEmpty {
                return data
            }
        }

        if let miniThumbData, !miniThumbData.isEmpty {
            return miniThumbData
        }
        return nil
    }

    // MARK: - Search & Delete

    private func recordOwnSentMessageID(_ id: Int64) {
        ownSentMessageIDs.insert(id)
        if ownSentMessageIDs.count > 500 {
            ownSentMessageIDs.removeAll()
            ownSentMessageIDs.insert(id)
        }
    }

    public func deleteMessages(chatID: Int64, messageIDs: [Int64]) async throws {
        guard let client, !messageIDs.isEmpty else { return }
        _ = try await client.deleteMessages(chatId: chatID, messageIds: messageIDs, revoke: true)
    }

    /// Inspects a Telegram message to verify it is a genuine non-forwarded media/document file
    /// (never a plain text message, poll, contact, forwarded post, or message with a personal caption)
    /// before bulk encryption, reformatting, or safe cleanup of obsolete chunks.
    public func inspectMessageSafety(chatID: Int64, messageID: Int64) async -> TelegramMessageSafetyInfo? {
        guard let msg = try? await fetchMessageWithLegacyFallback(chatID: chatID, messageID: messageID) else {
            return nil
        }
        let isForwarded = (msg.forwardInfo != nil)
        let isMediaOrDocument: Bool
        let caption: String
        let fileName: String

        switch msg.content {
        case .messageDocument(let d):
            isMediaOrDocument = true
            caption = d.caption.text
            fileName = d.document.fileName
        case .messageVideo(let v):
            isMediaOrDocument = true
            caption = v.caption.text
            fileName = v.video.fileName
        case .messageAudio(let a):
            isMediaOrDocument = true
            caption = a.caption.text
            fileName = a.audio.fileName
        case .messagePhoto(let p):
            isMediaOrDocument = true
            caption = p.caption.text
            fileName = "Photo_\(msg.id).jpg"
        case .messageAnimation(let an):
            isMediaOrDocument = true
            caption = an.caption.text
            fileName = an.animation.fileName
        default:
            // Plain text messages, polls, locations, contacts, voice notes, stickers, etc.
            isMediaOrDocument = false
            caption = ""
            fileName = ""
        }

        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSystemChunk = trimmedCaption.hasPrefix("FOLDED|")
            || fileName.hasPrefix("FOLDED_")
            || fileName.hasPrefix("FOLDED-")
            || fileName.hasPrefix("commit-")
        let isManifestCaption = trimmedCaption.contains(FoldedManifestV2.hashtag)
            || trimmedCaption.contains(FoldedManifestV1.hashtag)
        let hasPersonalCaption = !trimmedCaption.isEmpty && !isSystemChunk && !isManifestCaption

        return TelegramMessageSafetyInfo(
            isMediaOrDocument: isMediaOrDocument,
            isForwarded: isForwarded,
            hasPersonalCaption: hasPersonalCaption,
            isFoldedSystemChunk: isSystemChunk
        )
    }

    /// Finds any legacy v1 `#folded_manifest` / `manifest.json` messages in `chatID`,
    /// strictly excluding `#folded_manifest_v2` / `folded_manifest_v2*`.
    public func listLegacyV1ManifestMessageIDs(chatID: Int64) async -> [Int64] {
        var candidates = (try? await searchDocumentMessages(
            chatID: chatID,
            query: FoldedManifestV1.hashtag,
            limit: 15
        )) ?? []

        if candidates.isEmpty {
            let recent = (try? await fetchRecentDocumentMessages(chatID: chatID, fromMessageID: 0, limit: 150)) ?? []
            candidates = recent.filter { msg in
                msg.caption.contains(FoldedManifestV1.hashtag) || msg.fileName == FoldedManifestV1.fileName
            }
        }

        var ids: [Int64] = []
        var seen = Set<Int64>()
        for msg in candidates {
            if msg.caption.contains(FoldedManifestV2.hashtag)
                || msg.fileName.hasPrefix("folded_manifest_v2") {
                continue
            }
            let isV1 = msg.caption.contains(FoldedManifestV1.hashtag) || msg.fileName == FoldedManifestV1.fileName
            if isV1 && seen.insert(msg.messageID).inserted {
                ids.append(msg.messageID)
            }
        }
        return ids
    }

    public func searchDocumentMessages(chatID: Int64, query: String, limit: Int = 20) async throws -> [TelegramDocumentMessage] {
        guard let client else { throw TDLibServiceError.notStarted }
        let shouldClose = (activeStorageChatID != chatID)
        _ = try? await client.openChat(chatId: chatID)
        let result: [TelegramDocumentMessage]
        do {
            let found = try await client.searchChatMessages(
                chatId: chatID,
                filter: .searchMessagesFilterDocument,
                fromMessageId: 0,
                limit: limit,
                offset: 0,
                query: query,
                senderId: nil,
                topicId: nil
            )
            result = found.messages.compactMap(Self.extractDocumentMessage)
        } catch {
            if shouldClose { _ = try? await client.closeChat(chatId: chatID) }
            throw error
        }
        if shouldClose {
            _ = try? await client.closeChat(chatId: chatID)
        }
        return result
    }

    /// Paginates `getChatHistory` reliably even right after fresh login / attaching an existing private channel.
    /// Handles TDLib's supergroup cold-start behavior where the first `getChatHistory(fromMessageId: 0)` call
    /// returns only 1 locally cached `lastMessage` (or empty) before the server page hydrates.
    public func fetchRecentDocumentMessages(chatID: Int64, fromMessageID: Int64 = 0, limit: Int = 150) async throws -> [TelegramDocumentMessage] {
        guard let client else { throw TDLibServiceError.notStarted }
        let shouldClose = (activeStorageChatID != chatID)
        _ = try? await client.getChat(chatId: chatID)
        _ = try? await client.openChat(chatId: chatID)

        var collected: [TelegramDocumentMessage] = []
        var seenMessageIDs = Set<Int64>()
        var cursorID = fromMessageID
        var scannedCount = 0
        var coldStartRetries = 0

        do {
            while scannedCount < limit {
                let batchSize = min(50, limit - scannedCount)
                let result = try await client.getChatHistory(
                    chatId: chatID,
                    fromMessageId: cursorID,
                    limit: batchSize,
                    offset: 0,
                    onlyLocal: false
                )
                let batch = result.messages ?? []
                if batch.isEmpty {
                    // On a freshly opened channel, TDLib may return an empty batch on the very first call (cursorID == 0)
                    // OR right after returning only the single locally cached `chat.lastMessage` (scannedCount <= 1).
                    if scannedCount <= 1 && coldStartRetries < 4 {
                        coldStartRetries += 1
                        try? await Task.sleep(for: .milliseconds(350))
                        continue
                    }
                    break
                }
                var advancedCursor = false
                for msg in batch {
                    if seenMessageIDs.insert(msg.id).inserted {
                        scannedCount += 1
                        if let extracted = Self.extractDocumentMessage(msg) {
                            collected.append(extracted)
                        }
                    }
                }
                if let oldestID = batch.last?.id, oldestID != cursorID {
                    cursorID = oldestID
                    advancedCursor = true
                }
                if !advancedCursor {
                    break
                }
            }
        } catch {
            if shouldClose { _ = try? await client.closeChat(chatId: chatID) }
            throw error
        }

        if shouldClose {
            _ = try? await client.closeChat(chatId: chatID)
        }
        return collected
    }

    private static func extractDocumentMessage(_ msg: Message) -> TelegramDocumentMessage? {
        switch msg.content {
        case .messageDocument(let docMsg):
            let doc = docMsg.document
            return TelegramDocumentMessage(
                chatID: msg.chatId,
                messageID: msg.id,
                date: msg.date,
                fileName: doc.fileName,
                mimeType: doc.mimeType,
                remoteFileID: doc.document.remote.id,
                fileSize: max(doc.document.size, doc.document.expectedSize),
                caption: docMsg.caption.text
            )
        case .messageVideo(let vidMsg):
            let vid = vidMsg.video
            let name = vid.fileName.isEmpty ? "Video_\(msg.id).mp4" : vid.fileName
            let mime = vid.mimeType.isEmpty ? "video/mp4" : vid.mimeType
            return TelegramDocumentMessage(
                chatID: msg.chatId,
                messageID: msg.id,
                date: msg.date,
                fileName: name,
                mimeType: mime,
                remoteFileID: vid.video.remote.id,
                fileSize: max(vid.video.size, vid.video.expectedSize),
                caption: vidMsg.caption.text
            )
        case .messageAudio(let audMsg):
            let aud = audMsg.audio
            let name = aud.fileName.isEmpty ? "Audio_\(msg.id).mp3" : aud.fileName
            let mime = aud.mimeType.isEmpty ? "audio/mpeg" : aud.mimeType
            return TelegramDocumentMessage(
                chatID: msg.chatId,
                messageID: msg.id,
                date: msg.date,
                fileName: name,
                mimeType: mime,
                remoteFileID: aud.audio.remote.id,
                fileSize: max(aud.audio.size, aud.audio.expectedSize),
                caption: audMsg.caption.text
            )
        case .messagePhoto(let photoMsg):
            guard let best = photoMsg.photo.sizes.max(by: { ($0.width * $0.height) < ($1.width * $1.height) }) else {
                return nil
            }
            return TelegramDocumentMessage(
                chatID: msg.chatId,
                messageID: msg.id,
                date: msg.date,
                fileName: "Photo_\(msg.id).jpg",
                mimeType: "image/jpeg",
                remoteFileID: best.photo.remote.id,
                fileSize: max(best.photo.size, best.photo.expectedSize),
                caption: photoMsg.caption.text
            )
        default:
            return nil
        }
    }

    // MARK: - File Observer Management

    private func addFileObserver(fileID: Int, id: UUID, handler: @escaping @Sendable (TDLibKit.File) -> Void) {
        var bucket = fileUpdateWaiters[fileID] ?? [:]
        bucket[id] = handler
        fileUpdateWaiters[fileID] = bucket
    }

    private func removeFileObserver(fileID: Int, id: UUID) {
        fileUpdateWaiters[fileID]?.removeValue(forKey: id)
        if fileUpdateWaiters[fileID]?.isEmpty == true {
            fileUpdateWaiters.removeValue(forKey: fileID)
        }
    }
}

