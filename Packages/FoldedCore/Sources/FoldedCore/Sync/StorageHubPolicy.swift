import Foundation

/// Snapshot of a Telegram channel evaluated for eligibility as a private Folded Cloud storage hub.
public struct StorageChannelCandidate: Sendable, Equatable {
    public let id: Int64
    public let title: String
    public let isChannel: Bool
    public let isCreatorAndMember: Bool
    public let hasPublicUsername: Bool
    public let hasLinkedChat: Bool
    public let memberCount: Int

    public init(
        id: Int64,
        title: String,
        isChannel: Bool,
        isCreatorAndMember: Bool,
        hasPublicUsername: Bool,
        hasLinkedChat: Bool,
        memberCount: Int
    ) {
        self.id = id
        self.title = title
        self.isChannel = isChannel
        self.isCreatorAndMember = isCreatorAndMember
        self.hasPublicUsername = hasPublicUsername
        self.hasLinkedChat = hasLinkedChat
        self.memberCount = memberCount
    }
}

/// Real-time security & availability state of the configured Telegram storage hub.
public enum StorageHubHealth: Equatable, Sendable {
    case unknown
    case healthy(title: String, isSavedMessages: Bool)
    case outsidersDetected(title: String, memberCount: Int)
    case channelBecamePublic(title: String, username: String)
    case channelDeletedOrInaccessible(title: String?)

    public var isHealthy: Bool {
        if case .healthy = self { return true }
        return false
    }

    public var hasSecurityWarning: Bool {
        switch self {
        case .outsidersDetected, .channelBecamePublic: return true
        default: return false
        }
    }

    public var isInaccessible: Bool {
        if case .channelDeletedOrInaccessible = self { return true }
        return false
    }

    public var displayTitle: String {
        switch self {
        case .unknown: return L10n.tr("hub.checking")
        case .healthy(let title, let isSaved): return isSaved ? L10n.tr("hub.savedMessages") : title
        case .outsidersDetected(let title, _): return title
        case .channelBecamePublic(let title, _): return title
        case .channelDeletedOrInaccessible(let title): return title ?? L10n.tr("hub.channelUnavailable")
        }
    }
}

/// Pure, deterministic storage-channel security policy (formally verified in `StorageHubSecurity.lean`).
public enum StorageHubPolicy {
    /// A Telegram channel is eligible as a Folded Cloud storage hub IF AND ONLY IF:
    /// 1. It is a broadcast channel (`isChannel == true`)
    /// 2. The current user is its Creator and active member (`isCreatorAndMember == true`)
    /// 3. It is strictly private — NO public username (`hasPublicUsername == false`)
    /// 4. It has NO linked public discussion group (`hasLinkedChat == false`)
    /// 5. Member count is strictly verified as 1 (`memberCount == 1` — owner only; rejects unknown `0` and any `> 1`).
    public static func isEligiblePrivateSoloChannel(_ c: StorageChannelCandidate) -> Bool {
        c.isChannel
            && c.isCreatorAndMember
            && !c.hasPublicUsername
            && !c.hasLinkedChat
            && c.memberCount == 1
    }

    /// Evaluates the live security & availability health of a configured storage channel.
    public static func evaluateChannelHealth(
        title: String,
        isCreatorAndMember: Bool,
        activeUsername: String?,
        hasLinkedChat: Bool,
        memberCount: Int
    ) -> StorageHubHealth {
        guard isCreatorAndMember else {
            return .channelDeletedOrInaccessible(title: title)
        }
        if let username = activeUsername?.trimmingCharacters(in: .whitespacesAndNewlines), !username.isEmpty {
            return .channelBecamePublic(title: title, username: username)
        }
        if memberCount > 1 {
            return .outsidersDetected(title: title, memberCount: memberCount)
        }
        if hasLinkedChat {
            return .outsidersDetected(title: title, memberCount: max(2, memberCount))
        }
        return .healthy(title: title, isSavedMessages: false)
    }
}

