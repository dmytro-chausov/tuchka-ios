import Foundation

/// Уведомление с сервера: поделились файлом, упомянули в комментарии, напоминание.
public struct ServerNotification: Sendable, Identifiable, Hashable, Decodable {
    public let id: Int
    public let app: String
    public let subject: String
    public let message: String
    public let date: Date
    public let link: URL?

    private enum Keys: String, CodingKey { case notification_id, app, subject, message, datetime, link }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(Int.self, forKey: .notification_id)
        app = (try? c.decode(String.self, forKey: .app)) ?? ""
        subject = (try? c.decode(String.self, forKey: .subject)) ?? ""
        message = (try? c.decode(String.self, forKey: .message)) ?? ""
        date = ISODate.parse(try? c.decode(String.self, forKey: .datetime))
        link = (try? c.decode(String.self, forKey: .link)).flatMap { $0.isEmpty ? nil : URL(string: $0) }
    }
}

/// Событие из ленты: кто что создал, изменил, удалил.
public struct ActivityEvent: Sendable, Identifiable, Hashable, Decodable {
    public let id: Int
    public let type: String
    public let subject: String
    public let message: String
    public let date: Date
    /// Файл, о котором речь, относительно корня хранилища.
    public let path: String?

    private enum Keys: String, CodingKey { case activity_id, type, subject, message, datetime, object_type, object_name }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(Int.self, forKey: .activity_id)
        type = (try? c.decode(String.self, forKey: .type)) ?? ""
        subject = (try? c.decode(String.self, forKey: .subject)) ?? ""
        message = (try? c.decode(String.self, forKey: .message)) ?? ""
        date = ISODate.parse(try? c.decode(String.self, forKey: .datetime))
        let name = (try? c.decode(String.self, forKey: .object_name))?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        path = (try? c.decode(String.self, forKey: .object_type)) == "files" && !name.isEmpty ? name : nil
    }
}

enum ISODate {
    static func parse(_ text: String?) -> Date { text.flatMap { ISO8601DateFormatter().date(from: $0) } ?? .distantPast }
}

/// Статус, который видят другие люди на сервере.
public struct UserStatus: Sendable, Equatable, Decodable {
    public enum Kind: String, Sendable, CaseIterable, Decodable { case online, away, busy, dnd, invisible, offline }

    public var kind: Kind
    public var icon: String?
    public var message: String?
    public var clearAt: Date?

    private enum Keys: String, CodingKey { case status, icon, message, clearAt }

    public init(kind: Kind = .online, icon: String? = nil, message: String? = nil, clearAt: Date? = nil) {
        self.kind = kind
        self.icon = icon
        self.message = message
        self.clearAt = clearAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        kind = (try? c.decode(Kind.self, forKey: .status)) ?? .offline
        icon = try? c.decode(String.self, forKey: .icon)
        message = try? c.decode(String.self, forKey: .message)
        clearAt = (try? c.decode(Double.self, forKey: .clearAt)).map { Date(timeIntervalSince1970: $0) }
    }
}

extension CloudClient {
    // MARK: Уведомления

    public func notifications() async throws -> [ServerNotification] {
        do { return try await ocs([ServerNotification].self, "GET", "apps/notifications/api/v2/notifications") }
        catch CloudError.badResponse { return [] } // приложение на сервере есть, но уведомлять некому: пустой ответ 204
    }

    public func dismiss(_ notification: ServerNotification) async throws {
        try await send(request("DELETE", url("ocs/v2.php/apps/notifications/api/v2/notifications/\(notification.id)")))
    }

    public func dismissAllNotifications() async throws {
        try await send(request("DELETE", url("ocs/v2.php/apps/notifications/api/v2/notifications")))
    }

    // MARK: События

    /// Лента событий, новые сверху. `before` — номер последнего уже показанного.
    public func activity(before: Int? = nil, limit: Int = 50) async throws -> [ActivityEvent] {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.append(URLQueryItem(name: "since", value: String(before))) }
        do { return try await ocs([ActivityEvent].self, "GET", "apps/activity/api/v2/activity", query: query) }
        catch CloudError.http(304) { return [] } // дальше событий нет
        catch CloudError.redirected { return [] } // то же самое: 304
    }

    // MARK: Статус

    private static var statusPath: String { "apps/user_status/api/v1/user_status" }

    /// nil, если человек ещё не ставил статус.
    public func userStatus() async throws -> UserStatus? {
        do { return try await ocs(UserStatus.self, "GET", Self.statusPath) } catch CloudError.notFound { return nil }
    }

    public func setStatus(_ status: UserStatus) async throws {
        _ = try await ocs(UserStatus.self, "PUT", Self.statusPath + "/status", query: [URLQueryItem(name: "statusType", value: status.kind.rawValue)])
        let message = status.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !message.isEmpty || status.icon != nil else {
            try await send(request("DELETE", url("ocs/v2.php/" + Self.statusPath + "/message")))
            return
        }
        var query = [URLQueryItem(name: "message", value: message)]
        if let icon = status.icon { query.append(URLQueryItem(name: "statusIcon", value: icon)) }
        if let date = status.clearAt { query.append(URLQueryItem(name: "clearAt", value: String(Int(date.timeIntervalSince1970)))) }
        _ = try await ocs(UserStatus.self, "PUT", Self.statusPath + "/message/custom", query: query)
    }
}
