import Foundation

public struct Account: Codable, Hashable, Sendable, Identifiable {
    public var server: URL
    /// То, чем входят (может быть почтой).
    public var loginName: String
    /// Настоящий идентификатор, он стоит в адресах WebDAV.
    public var userID: String
    public var displayName: String
    /// SHA-256 сертификата, который пользователь подтвердил сам (самоподписанный сервер дома).
    public var trustedCertificate: Data?

    public var id: String { userID + "@" + server.absoluteString }

    public init(server: URL, loginName: String, userID: String, displayName: String, trustedCertificate: Data? = nil) {
        self.server = server
        self.loginName = loginName
        self.userID = userID
        self.displayName = displayName
        self.trustedCertificate = trustedCertificate
    }
}

public struct RemoteItem: Codable, Hashable, Sendable, Identifiable {
    public var path: String
    public var isFolder: Bool
    public var etag: String
    public var fileID: String
    public var size: Int64
    public var modified: Date
    public var contentType: String
    public var permissions: String
    public var isFavorite: Bool
    public var hasPreview: Bool
    /// Сколько файлов и папок лежит прямо внутри, если сервер это сообщил.
    public var childCount: Int?

    public var id: String { fileID.isEmpty ? path : fileID }
    public var name: String { RemotePath.name(path) }

    // Буквы прав Nextcloud: W — запись в файл, C/K — создание в папке, D — удаление, N/V — переименование и перенос, R — «поделиться».
    public var canDelete: Bool { permissions.isEmpty || permissions.contains("D") }
    public var canRename: Bool { permissions.isEmpty || permissions.contains("N") }
    public var canMove: Bool { permissions.isEmpty || permissions.contains("V") }
    public var canShare: Bool { permissions.isEmpty || permissions.contains("R") }
    public var canCreateInside: Bool { isFolder && (permissions.isEmpty || permissions.contains("C")) }

    public init(path: String, isFolder: Bool, etag: String = "", fileID: String = "", size: Int64 = 0,
                modified: Date = .distantPast, contentType: String = "", permissions: String = "",
                isFavorite: Bool = false, hasPreview: Bool = false, childCount: Int? = nil) {
        self.path = path
        self.isFolder = isFolder
        self.etag = etag
        self.fileID = fileID
        self.size = size
        self.modified = modified
        self.contentType = contentType
        self.permissions = permissions
        self.isFavorite = isFavorite
        self.hasPreview = hasPreview
        self.childCount = childCount
    }
}

public struct UserInfo: Sendable, Equatable {
    public var id: String
    public var displayName: String
    public var used: Int64
    /// Квота, а без неё размер диска или, если он неизвестен, занятое вместе со свободным. nil — сервер не сообщил.
    public var total: Int64?
    /// Место ограничено квотой, а не диском сервера.
    public var hasQuota: Bool
    /// Свободно на диске сервера; известно, когда квоты нет.
    public var free: Int64?
    /// Размер всего диска. Его сервер говорит только администратору.
    public var disk: Int64?
}

public struct StorageBreakdown: Codable, Sendable, Equatable {
    public var photos: Int64
    public var videos: Int64

    public init(photos: Int64 = 0, videos: Int64 = 0) {
        self.photos = photos
        self.videos = videos
    }
}

public enum CloudError: Error, Equatable, Sendable {
    case badAddress
    case notNextcloud
    case unauthorized
    case forbidden
    case notFound
    /// Файл на сервере уже другой (HTTP 412).
    case changedOnServer
    case alreadyExists
    case locked
    case noSpace
    case maintenance
    case redirected(String)
    case untrustedCertificate(sha256: Data)
    case loginExpired
    case http(Int)
    case badResponse

    static func from(status: Int) -> CloudError {
        switch status {
        case 401: .unauthorized
        case 403: .forbidden
        case 404: .notFound
        case 405: .alreadyExists
        case 412: .changedOnServer
        case 423: .locked
        case 503: .maintenance
        case 507: .noSpace
        default: .http(status)
        }
    }
}
