import Foundation

/// Доступ к файлу или папке: ссылка либо человек или группа на том же сервере.
public struct Share: Sendable, Identifiable, Hashable, Decodable {
    public enum Kind: Int, Sendable { case user = 0, group = 1, link = 3, email = 4, remote = 6, team = 7, other = -1 }

    public struct Permissions: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let read = Self(rawValue: 1), update = Self(rawValue: 2), create = Self(rawValue: 4)
        public static let delete = Self(rawValue: 8), share = Self(rawValue: 16)
        /// Файл нельзя «создать» или «удалить» внутри него самого, сервер такие права отклоняет.
        public static func edit(folder: Bool) -> Self { folder ? [.read, .update, .create, .delete] : [.read, .update] }
    }

    public let id: String
    public let kind: Kind
    /// Кому открыт доступ: имя для показа. У ссылки пусто.
    public let recipient: String
    public let owner: String
    public let path: String
    public let isFolder: Bool
    public let permissions: Permissions
    public let link: URL?
    public let label: String
    public let note: String
    public let hasPassword: Bool
    /// Последний день доступа, «2027-01-31».
    public let expires: String?
    public let hidesDownload: Bool

    private enum Keys: String, CodingKey {
        case id, share_type, share_with, share_with_displayname, displayname_owner, path, file_target, item_type, permissions
        case url, label, note, password, expiration, hide_download
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        // Разные версии сервера отдают номера то числом, то строкой.
        func text(_ key: Keys) -> String? {
            if let s = try? c.decode(String.self, forKey: key) { return s }
            return (try? c.decode(Int.self, forKey: key)).map(String.init)
        }
        guard let id = text(.id) else { throw CloudError.badResponse }
        self.id = id
        kind = text(.share_type).flatMap { Int($0) }.flatMap(Kind.init) ?? .other
        recipient = kind == .link ? "" : text(.share_with_displayname) ?? text(.share_with) ?? ""
        owner = text(.displayname_owner) ?? ""
        path = (text(.path) ?? text(.file_target) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        isFolder = text(.item_type) == "folder"
        permissions = Permissions(rawValue: text(.permissions).flatMap { Int($0) } ?? 1)
        link = text(.url).flatMap { URL(string: $0) }
        label = text(.label) ?? ""
        note = text(.note) ?? ""
        hasPassword = kind == .link && !(text(.password) ?? "").isEmpty
        expires = text(.expiration).map { String($0.prefix(10)) }.flatMap { $0.isEmpty ? nil : $0 }
        hidesDownload = text(.hide_download) == "1" || (try? c.decode(Bool.self, forKey: .hide_download)) == true
    }
}

/// Кому можно открыть доступ.
public struct ShareTarget: Sendable, Identifiable, Hashable {
    public let kind: Share.Kind
    public let value: String
    public let name: String
    public var id: String { "\(kind.rawValue)/\(value)" }
}

/// Что поменять в доступе. `nil` оставляет как было, пустая строка убирает пароль или срок.
public struct ShareChanges: Sendable {
    public var permissions: Share.Permissions?
    public var password: String?
    public var expires: String?
    public var label: String?
    public var note: String?
    public var hidesDownload: Bool?
    public init() {}

    fileprivate var steps: [[URLQueryItem]] {
        // Старые серверы принимают за раз только одно изменение.
        var all: [[URLQueryItem]] = []
        func add(_ name: String, _ value: String?) { if let value { all.append([URLQueryItem(name: name, value: value)]) } }
        add("permissions", permissions.map { String($0.rawValue) })
        add("password", password)
        add("expireDate", expires)
        add("label", label)
        add("note", note)
        add("hideDownload", hidesDownload.map { $0 ? "true" : "false" })
        return all
    }
}

extension CloudClient {
    private static let sharesPath = "apps/files_sharing/api/v1/shares"

    /// Доступы к одному файлу или папке.
    public func shares(of path: String) async throws -> [Share] {
        try await ocs([Share].self, "GET", Self.sharesPath, query: [URLQueryItem(name: "path", value: "/" + path), URLQueryItem(name: "reshares", value: "true")])
    }

    /// Всё, чем поделились со мной (`withMe`) или чем поделился я.
    public func allShares(withMe: Bool) async throws -> [Share] {
        try await ocs([Share].self, "GET", Self.sharesPath, query: withMe ? [URLQueryItem(name: "shared_with_me", value: "true")] : [])
    }

    /// Новая ссылка. Пароль сразу: на некоторых серверах без него ссылку создать нельзя.
    public func createLink(_ path: String, password: String? = nil) async throws -> Share {
        var query = [URLQueryItem(name: "path", value: "/" + path), URLQueryItem(name: "shareType", value: "3")]
        if let password, !password.isEmpty { query.append(URLQueryItem(name: "password", value: password)) }
        return try await ocs(Share.self, "POST", Self.sharesPath, query: query)
    }

    public func share(_ path: String, with target: ShareTarget, permissions: Share.Permissions) async throws -> Share {
        try await ocs(Share.self, "POST", Self.sharesPath, query: [
            URLQueryItem(name: "path", value: "/" + path), URLQueryItem(name: "shareType", value: String(target.kind.rawValue)),
            URLQueryItem(name: "shareWith", value: target.value), URLQueryItem(name: "permissions", value: String(permissions.rawValue)),
        ])
    }

    public func update(_ share: Share, _ changes: ShareChanges) async throws {
        for step in changes.steps { _ = try await ocs(Share.self, "PUT", Self.sharesPath + "/" + share.id, query: step) }
    }

    public func remove(_ share: Share) async throws {
        try await send(request("DELETE", url("ocs/v2.php/" + Self.sharesPath + "/" + share.id)))
    }

    /// Ищет людей и группы на сервере.
    public func shareTargets(_ text: String, folder: Bool) async throws -> [ShareTarget] {
        struct Found: Decodable {
            struct Entry: Decodable {
                struct Value: Decodable { let shareWith: String }
                let label: String
                let value: Value
            }
            struct Exact: Decodable { let users: [Entry]?; let groups: [Entry]? }
            let exact: Exact?
            let users: [Entry]?
            let groups: [Entry]?
        }
        let found = try await ocs(Found.self, "GET", "apps/files_sharing/api/v1/sharees", query: [
            URLQueryItem(name: "search", value: text), URLQueryItem(name: "itemType", value: folder ? "folder" : "file"),
            URLQueryItem(name: "shareType[]", value: "0"), URLQueryItem(name: "shareType[]", value: "1"),
            URLQueryItem(name: "perPage", value: "25"), URLQueryItem(name: "lookup", value: "false"),
        ])
        var seen = Set<String>()
        func targets(_ entries: [Found.Entry]?, _ kind: Share.Kind) -> [ShareTarget] {
            (entries ?? []).map { ShareTarget(kind: kind, value: $0.value.shareWith, name: $0.label) }
        }
        return (targets(found.exact?.users, .user) + targets(found.users, .user) + targets(found.exact?.groups, .group) + targets(found.groups, .group))
            .filter { seen.insert($0.id).inserted }
    }
}
