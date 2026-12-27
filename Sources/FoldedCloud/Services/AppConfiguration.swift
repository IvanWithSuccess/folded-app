import FoldedCore
import Foundation

public struct AppConfiguration: Sendable {
    public let telegramAPIID: Int
    public let telegramAPIHash: String
    public let appGroupID: String
    public let githubRepo: String
    public let appVersion: String

    public init(
        telegramAPIID: Int,
        telegramAPIHash: String,
        appGroupID: String,
        githubRepo: String = "IvanWithSuccess/folded-app",
        appVersion: String = "2.0.0"
    ) {
        self.telegramAPIID = telegramAPIID
        self.telegramAPIHash = telegramAPIHash
        self.appGroupID = appGroupID
        self.githubRepo = githubRepo
        self.appVersion = appVersion
    }

    public static func fromBundle(_ bundle: Bundle = .main) -> AppConfiguration {
        let idStr = (bundle.object(forInfoDictionaryKey: "FoldedTelegramAPIID") as? String) ?? "0"
        let apiID = Int(idStr.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let apiHash = ((bundle.object(forInfoDictionaryKey: "FoldedTelegramAPIHash") as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let groupID = ((bundle.object(forInfoDictionaryKey: "FoldedAppGroupID") as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let repo = ((bundle.object(forInfoDictionaryKey: "FoldedGitHubRepo") as? String) ?? "IvanWithSuccess/folded-app")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = ((bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "2.0.0")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return AppConfiguration(
            telegramAPIID: apiID,
            telegramAPIHash: apiHash,
            appGroupID: groupID,
            githubRepo: repo.isEmpty ? "IvanWithSuccess/folded-app" : repo,
            appVersion: version.isEmpty ? "2.0.0" : version
        )
    }

    public var hasTelegramCredentials: Bool {
        telegramAPIID > 0 && !telegramAPIHash.isEmpty && !telegramAPIHash.contains("$(")
    }
}

