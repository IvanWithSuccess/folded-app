import Foundation

public enum IPCRequest: Codable, Sendable {
    case ping
    case fetchFile(fileID: String, destinationPath: String)
    case fetchThumbnail(fileID: String)
    case uploadFile(sourcePath: String, parentFolderID: String?, fileName: String, replacingFileID: String?)
    case createFolder(name: String, parentFolderID: String?)
    case renameItem(itemID: String, isFolder: Bool, newName: String)
    case moveItem(itemID: String, isFolder: Bool, newParentID: String?)
    case deleteItem(itemID: String, isFolder: Bool, permanent: Bool)
    case restoreItem(itemID: String, isFolder: Bool)
}

public enum IPCMessage: Codable, Sendable {
    case pong(isAuthenticated: Bool)
    case progress(completedBytes: Int64, totalBytes: Int64)
    case fileReady(filePath: String)
    case thumbnailReady(filePath: String?)
    case fileCreated(FileRecord)
    case folderCreated(FolderRecord)
    case ok
    case error(String)
}

public enum IPCError: Error, LocalizedError, Sendable {
    case hostNotRunning
    case remoteError(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .hostNotRunning: return AppPaths.hostDisconnectedReason
        case .remoteError(let msg): return msg
        case .invalidResponse: return L10n.tr("error.ipc.invalidResponse")
        }
    }
}
