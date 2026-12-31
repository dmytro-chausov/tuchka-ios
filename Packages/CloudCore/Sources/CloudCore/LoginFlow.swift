import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Вход «Login Flow v2»: пользователь подтверждает доступ в браузере, приложение получает отдельный пароль.
/// Настоящий пароль приложение не видит.
public struct LoginFlow: Sendable {
    public struct Ticket: Sendable {
        public let server: URL
        public let loginPage: URL
        let pollURL: URL
        let token: String
    }

    public struct Credentials: Sendable, Equatable {
        public let loginName: String
        public let appPassword: String
    }

    private let transport: Transport
    private let userAgent: String

    public init(userAgent: String, trustedCertificate: Data? = nil) {
        self.userAgent = userAgent
        transport = Transport(followsRedirects: true, trustedCertificate: trustedCertificate)
    }

    /// «cloud.example.com/index.php/apps/files» → https://cloud.example.com
    public static func normalize(address: String) throws -> URL {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty else { throw CloudError.badAddress }
        parts.scheme = scheme
        parts.user = nil; parts.password = nil; parts.query = nil; parts.fragment = nil
        var path = parts.path
        for marker in ["/index.php", "/remote.php", "/apps/", "/login", "/status.php"] {
            if let range = path.range(of: marker) { path = String(path[..<range.lowerBound]) }
        }
        while path.hasSuffix("/") { path.removeLast() }
        parts.path = path
        guard let url = parts.url else { throw CloudError.badAddress }
        return url
    }

    public func start(server typed: URL) async throws -> Ticket {
        struct Status: Decodable { let installed: Bool; let maintenance: Bool }
        // Узнаём настоящий адрес: сервер мог перенаправить с http на https.
        let (statusData, statusResponse) = try await transport.data(request("GET", typed.appending(path: "status.php")))
        guard statusResponse.statusCode == 200, let status = try? JSONDecoder().decode(Status.self, from: statusData),
              status.installed else { throw CloudError.notNextcloud }
        if status.maintenance { throw CloudError.maintenance }
        var server = typed
        if let final = statusResponse.url, final.lastPathComponent == "status.php" {
            server = try Self.normalize(address: final.absoluteString)
        }

        struct Reply: Decodable {
            struct Poll: Decodable { let token: String; let endpoint: URL }
            let poll: Poll
            let login: URL
        }
        let (data, response) = try await transport.data(request("POST", server.appending(path: "index.php/login/v2")))
        guard response.statusCode == 200 else { throw CloudError.from(status: response.statusCode) }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              let login = Self.rebase(reply.login, onto: server), let poll = Self.rebase(reply.poll.endpoint, onto: server)
        else { throw CloudError.notNextcloud }
        return Ticket(server: server, loginPage: login, pollURL: poll, token: reply.poll.token)
    }

    /// За обратным прокси сервер нередко отвечает адресом http:// или внутренним именем.
    /// Берём схему, имя и порт, по которым мы до него уже достучались.
    static func rebase(_ url: URL, onto server: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        parts.scheme = server.scheme
        parts.host = server.host
        parts.port = server.port
        return parts.url
    }

    /// Ждёт подтверждения в браузере. Билет живёт 20 минут, ответ с паролем приходит один раз.
    public func wait(for ticket: Ticket, interval: Duration = .seconds(1.5)) async throws -> Credentials {
        struct Reply: Decodable { let loginName: String; let appPassword: String }
        let deadline = Date().addingTimeInterval(20 * 60)
        while Date() < deadline {
            try Task.checkCancellation()
            var poll = request("POST", ticket.pollURL)
            poll.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            poll.httpBody = Data("token=\(RemotePath.encode(component: ticket.token))".utf8)
            do {
                let (data, response) = try await transport.data(poll)
                if response.statusCode == 200 {
                    guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw CloudError.badResponse }
                    return Credentials(loginName: reply.loginName, appPassword: reply.appPassword)
                }
            } catch is URLError {
                // Пока открыт браузер, система может оборвать соединение: просто спросим ещё раз.
            }
            try await Task.sleep(for: interval)
        }
        throw CloudError.loginExpired
    }

    private func request(_ method: String, _ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}
