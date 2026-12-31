import Foundation

/// Что было на обеих сторонах после последней удачной синхронизации.
public struct SyncState: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        public var isFolder: Bool
        /// У папки пустой etag означает «при следующей проверке заглянуть внутрь».
        public var etag: String
        public var size: Int64
        public var localModified: Double

        public init(isFolder: Bool, etag: String, size: Int64 = 0, localModified: Double = 0) {
            self.isFolder = isFolder
            self.etag = etag
            self.size = size
            self.localModified = localModified
        }
    }

    public var entries: [String: Entry]
    public init(entries: [String: Entry] = [:]) { self.entries = entries }
}

public struct LocalEntry: Sendable, Equatable {
    public var isFolder: Bool
    public var size: Int64
    public var modified: Double

    public init(isFolder: Bool, size: Int64 = 0, modified: Double = 0) {
        self.isFolder = isFolder
        self.size = size
        self.modified = modified
    }

    func matches(_ entry: SyncState.Entry) -> Bool {
        if isFolder || entry.isFolder { return isFolder == entry.isFolder }
        return size == entry.size && abs(modified - entry.localModified) < 0.001
    }
}

public enum SyncAction: Equatable, Sendable {
    case createLocalFolder(String)
    case createRemoteFolder(String)
    case download(String)
    /// etag — версия на сервере, которую заменяем; nil — на сервере файла быть не должно.
    case upload(String, replacing: String?)
    case deleteLocal(String, isFolder: Bool)
    case deleteRemote(String, isFolder: Bool, etag: String)
    /// Изменилось с обеих сторон: если содержимое разное, сохраняем обе версии.
    case resolveConflict(String)
    /// Файл с одной стороны, папка с другой.
    case setLocalAside(String)
    /// Уже одинаково, остаётся запомнить.
    case remember(String)
    case forget(String)

    public var path: String {
        switch self {
        case .createLocalFolder(let p), .createRemoteFolder(let p), .download(let p), .upload(let p, _),
             .deleteLocal(let p, _), .deleteRemote(let p, _, _), .resolveConflict(let p), .setLocalAside(let p),
             .remember(let p), .forget(let p): p
        }
    }
}

public struct SyncReport: Sendable, Equatable {
    public struct Failure: Sendable, Equatable {
        public var path: String
        public var error: String
    }

    public var uploaded = 0
    public var downloaded = 0
    public var deletedLocally = 0
    public var deletedRemotely = 0
    public var conflicts: [String] = []
    public var failures: [Failure] = []

    public init() {}
    public var isEmpty: Bool { self == SyncReport() }
}

public struct SyncProgress: Sendable, Equatable {
    public var done: Int
    public var total: Int
    public var current: String
}

public enum SyncError: Error, Equatable, Sendable {
    /// Синхронизация удалила бы слишком много. Нужен явный ответ пользователя.
    case tooManyDeletions(local: Int, remote: Int)
    case localFolderMissing
    case remoteFolderMissing
}
