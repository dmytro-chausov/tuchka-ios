import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Клиент сервера Nextcloud: файлы по WebDAV, остальное (профиль, ссылки) по OCS.
public final class CloudClient: Sendable {
    public enum Overwrite: Sendable, Equatable {
        case always
        /// Только если файла ещё нет.
        case never
        /// Только если на сервере всё ещё эта версия.
        case ifMatches(String)
    }

    public struct UploadResult: Sendable, Equatable {
        public var etag: String
        public var fileID: String
    }

    public let account: Account
    private let authorization: String
    private let userAgent: String
    let transport: Transport
    private let chunkSize: Int64

    public init(account: Account, password: String, userAgent: String, chunkSize: Int64 = 10 * 1024 * 1024) {
        self.account = account
        self.userAgent = userAgent
        self.chunkSize = max(chunkSize, 5 * 1024 * 1024) // меньше 5 МБ сервер не принимает
        authorization = "Basic " + Data("\(account.loginName):\(password)".utf8).base64EncodedString()
        transport = Transport(followsRedirects: false, trustedCertificate: account.trustedCertificate)
    }

    deinit { transport.invalidate() }

    // MARK: Адреса

    func url(_ encodedPath: String, query: [URLQueryItem] = []) -> URL {
        var parts = URLComponents(url: account.server, resolvingAgainstBaseURL: false)!
        parts.percentEncodedPath += "/" + encodedPath
        if !query.isEmpty {
            parts.queryItems = query
            // Foundation оставляет «+» как есть, а PHP читает его как пробел.
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return parts.url!
    }

    private var filesRoot: String { "remote.php/dav/files/" + RemotePath.encode(component: account.userID) }

    func fileURL(_ path: String) -> URL {
        url(path.isEmpty ? filesRoot + "/" : filesRoot + "/" + RemotePath.encode(path))
    }

    var davRootPath: String {
        account.server.path + "/remote.php/dav/files/" + account.userID
    }

    func request(_ method: String, _ url: URL, headers: [String: String] = [:], body: String? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            request.httpBody = Data(body.utf8)
            if headers["Content-Type"] == nil {
                request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            }
        }
        return request
    }

    func check(_ response: HTTPURLResponse) throws {
        switch response.statusCode {
        case 200..<300: return
        case 300..<400: throw CloudError.redirected(response.value(forHTTPHeaderField: "Location") ?? "")
        default: throw CloudError.from(status: response.statusCode)
        }
    }

    @discardableResult
    func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await transport.data(request)
        try check(response)
        return data
    }

    // MARK: Списки

    static let namespaces = #"xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns""#
    static let properties = """
    <d:prop><d:getetag/><d:getlastmodified/><d:resourcetype/><d:getcontenttype/><d:getcontentlength/>\
    <oc:size/><oc:fileid/><oc:permissions/><oc:favorite/><nc:has-preview/>\
    <nc:contained-folder-count/><nc:contained-file-count/></d:prop>
    """

    private func items(_ request: URLRequest) async throws -> [RemoteItem] {
        let (data, response) = try await transport.data(request)
        try check(response)
        guard response.statusCode == 207 else { throw CloudError.badResponse }
        return try MultiStatusParser.parse(data, rootPath: davRootPath)
    }

    private func propfind(_ path: String, depth: Int) async throws -> [RemoteItem] {
        try await items(request("PROPFIND", fileURL(path), headers: ["Depth": String(depth)],
                                body: #"<?xml version="1.0"?><d:propfind \#(Self.namespaces)>\#(Self.properties)</d:propfind>"#))
    }

    public func item(at path: String) async throws -> RemoteItem {
        guard let item = try await propfind(path, depth: 0).first else { throw CloudError.badResponse }
        return item
    }

    /// Сама папка и её содержимое.
    public func list(_ path: String) async throws -> (folder: RemoteItem, children: [RemoteItem]) {
        let all = try await propfind(path, depth: 1)
        guard let folder = all.first(where: { $0.path == path }) else { throw CloudError.badResponse }
        return (folder, all.filter { $0.path != path })
    }

    public func favorites() async throws -> [RemoteItem] {
        try await items(request("REPORT", fileURL(""), body: """
        <?xml version="1.0"?><oc:filter-files \(Self.namespaces)>\(Self.properties)\
        <oc:filter-rules><oc:favorite>1</oc:favorite></oc:filter-rules></oc:filter-files>
        """))
    }

    public func search(_ text: String, limit: Int = 100) async throws -> [RemoteItem] {
        let pattern = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        return try await search(where: Self.like("displayname", "%\(pattern)%"), select: Self.properties, offset: 0, limit: limit)
    }

    /// Фото и видео со всего облака, новые сверху.
    public func media(offset: Int = 0, limit: Int = 200) async throws -> [RemoteItem] {
        try await search(where: "<d:or>\(Self.like("getcontenttype", "image/%"))\(Self.like("getcontenttype", "video/%"))</d:or>",
                         select: Self.properties, offset: offset, limit: limit)
    }

    /// Готовой разбивки по типам у сервера нет, поэтому складываем размеры найденных файлов.
    public func storageBreakdown(page: Int = 1000) async throws -> StorageBreakdown {
        func total(_ type: String) async throws -> Int64 {
            var sum: Int64 = 0, offset = 0, seen = Set<String>()
            while true {
                let found = try await search(where: Self.like("getcontenttype", type),
                                             select: "<d:prop><oc:size/><oc:fileid/></d:prop>", offset: offset, limit: page)
                let new = found.filter { seen.insert($0.id).inserted }
                sum += new.reduce(0) { $0 + $1.size }
                offset += found.count
                // Сервер, который не понимает смещение, отдавал бы одну и ту же страницу без конца.
                if found.count < page || new.isEmpty { return sum }
            }
        }
        async let photos = total("image/%")
        async let videos = total("video/%")
        return try await StorageBreakdown(photos: photos, videos: videos)
    }

    static func like(_ property: String, _ pattern: String) -> String {
        "<d:like><d:prop><d:\(property)/></d:prop><d:literal>\(pattern.xmlEscaped)</d:literal></d:like>"
    }

    func search(where condition: String, select: String, offset: Int, limit: Int) async throws -> [RemoteItem] {
        try await searchEntries(where: condition, select: select, offset: offset, limit: limit)
            .compactMap { MultiStatusParser.makeItem($0, rootPath: davRootPath) }
    }

    func searchEntries(where condition: String, select: String, offset: Int, limit: Int) async throws -> [MultiStatusParser.Entry] {
        try MultiStatusParser.entries(try await send(request("SEARCH", url("remote.php/dav/"), headers: ["Content-Type": "text/xml"], body: """
        <?xml version="1.0"?><d:searchrequest \(Self.namespaces)><d:basicsearch>\
        <d:select>\(select)</d:select>\
        <d:from><d:scope><d:href>/files/\(RemotePath.encode(component: account.userID))</d:href><d:depth>infinity</d:depth></d:scope></d:from>\
        <d:where>\(condition)</d:where>\
        <d:orderby><d:order><d:prop><d:getlastmodified/></d:prop><d:descending/></d:order></d:orderby>\
        <d:limit><d:nresults>\(limit)</d:nresults><s:firstresult xmlns:s="https://github.com/icewind1991/SearchDAV/ns">\(offset)</s:firstresult></d:limit></d:basicsearch></d:searchrequest>
        """)))
    }

    // MARK: Действия

    public func createFolder(_ path: String) async throws {
        try await send(request("MKCOL", fileURL(path)))
    }

    /// Создаёт папку вместе с недостающими родителями.
    public func ensureFolder(_ path: String) async throws {
        var current = ""
        for part in path.split(separator: "/") {
            current = RemotePath.join(current, String(part))
            do { try await createFolder(current) } catch CloudError.alreadyExists {}
        }
    }

    public func delete(_ path: String, ifMatches etag: String? = nil) async throws {
        var headers: [String: String] = [:]
        if let etag, !etag.isEmpty { headers["If-Match"] = "\"\(etag)\"" }
        try await send(request("DELETE", fileURL(path), headers: headers))
    }

    public func move(_ path: String, to destination: String) async throws {
        do {
            try await send(request("MOVE", fileURL(path), headers: [
                "Destination": fileURL(destination).absoluteString, "Overwrite": "F",
            ]))
        } catch CloudError.changedOnServer { throw CloudError.alreadyExists }
    }

    public func setFavorite(_ path: String, _ value: Bool) async throws {
        try await send(request("PROPPATCH", fileURL(path), body: """
        <?xml version="1.0"?><d:propertyupdate \(Self.namespaces)><d:set><d:prop>\
        <oc:favorite>\(value ? 1 : 0)</oc:favorite></d:prop></d:set></d:propertyupdate>
        """))
    }

    // MARK: Передача файлов

    /// Скачивает во временный файл и переносит его в `destination`, заменяя прежний. Возвращает etag скачанной версии.
    @discardableResult
    public func download(_ path: String, to destination: URL, progress: ProgressHandler? = nil) async throws -> String {
        try await download(request("GET", fileURL(path)), to: destination, progress: progress)
    }

    @discardableResult
    func download(_ request: URLRequest, to destination: URL, progress: ProgressHandler?) async throws -> String {
        let (temporary, response) = try await transport.download(request, progress: progress)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try check(response)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: temporary, to: destination)
        return Self.etag(response)
    }

    public func upload(_ file: URL, to path: String, modified: Date? = nil, overwrite: Overwrite = .always,
                       progress: ProgressHandler? = nil) async throws -> UploadResult {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        var headers = ["Content-Type": "application/octet-stream"]
        if let modified { headers["X-OC-MTime"] = String(Int64(modified.timeIntervalSince1970)) }
        if size > chunkSize * 2 {
            return try await uploadInChunks(file, size: size, to: path, headers: headers, overwrite: overwrite, progress: progress)
        }
        switch overwrite {
        case .always: break
        case .never: headers["If-None-Match"] = "*"
        case .ifMatches(let etag): headers["If-Match"] = "\"\(etag)\""
        }
        let (_, response) = try await transport.upload(request("PUT", fileURL(path), headers: headers), file: file, progress: progress)
        try check(response)
        return Self.result(response)
    }

    /// Запрос для фоновой сессии iOS: она сама закончит передачу при закрытом приложении. Существующий файл не затирает (ответ 412).
    public func backgroundUploadRequest(to path: String, modified: Date?) -> URLRequest {
        var headers = ["Content-Type": "application/octet-stream", "If-None-Match": "*"]
        if let modified { headers["X-OC-MTime"] = String(Int64(modified.timeIntervalSince1970)) }
        return request("PUT", fileURL(path), headers: headers)
    }

    /// Загружает в папку, не затирая чужой файл: занятое имя получает номер. Возвращает итоговый путь.
    /// При `skipIdentical` файл того же имени и размера считается уже загруженным.
    @discardableResult
    public func uploadKeepingBoth(_ file: URL, name: String, to folder: String, modified: Date? = nil, skipIdentical: Bool = false,
                                  progress: ProgressHandler? = nil) async throws -> String {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        for number in 1...99 {
            let path = RemotePath.join(folder, number == 1 ? name : RemotePath.adding(suffix: String(number), to: name))
            do {
                _ = try await upload(file, to: path, modified: modified, overwrite: .never, progress: progress)
                return path
            } catch CloudError.changedOnServer {
                if skipIdentical, try await item(at: path).size == size { return path }
            }
        }
        throw CloudError.alreadyExists
    }

    /// Загрузка частями, вторая версия протокола: папка в uploads, пронумерованные части, сборка через MOVE.
    private func uploadInChunks(_ file: URL, size: Int64, to path: String, headers: [String: String], overwrite: Overwrite,
                                progress: ProgressHandler?) async throws -> UploadResult {
        let chunk = max(chunkSize, size / 9_000 + 1) // частей не больше 10 000
        let session = "remote.php/dav/uploads/\(RemotePath.encode(component: account.userID))/tuchka-\(UUID().uuidString.lowercased())"
        let common = ["Destination": fileURL(path).absoluteString, "OC-Total-Length": String(size)]
        try await verify(path, overwrite)
        try await send(request("MKCOL", url(session), headers: common))
        do {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let part = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: part) }
            var offset: Int64 = 0
            var number = 1
            while offset < size {
                try Task.checkCancellation()
                guard let data = try handle.read(upToCount: Int(min(chunk, size - offset))), !data.isEmpty else {
                    throw CloudError.badResponse // файл укоротили во время отправки
                }
                try data.write(to: part)
                let start = Double(offset) / Double(size), share = Double(data.count) / Double(size)
                try await putChunk(part, to: url(session + "/" + String(format: "%05d", number)), headers: common) { fraction in
                    progress?(start + share * fraction)
                }
                offset += Int64(data.count)
                number += 1
                progress?(Double(offset) / Double(size))
            }
            try await verify(path, overwrite)
            var finish = request("MOVE", url(session + "/.file"), headers: headers.merging(common) { $1 })
            finish.timeoutInterval = 600 // большой файл сервер собирает долго
            let (_, response) = try await transport.data(finish)
            try check(response)
            return Self.result(response)
        } catch {
            // Убираем за собой и при отмене, поэтому отдельная задача.
            let cleanup = request("DELETE", url(session))
            Task { [transport] in _ = try? await transport.data(cleanup) }
            throw error
        }
    }

    private func putChunk(_ part: URL, to url: URL, headers: [String: String], progress: @escaping ProgressHandler) async throws {
        var attempt = 0
        while true {
            do {
                let (_, response) = try await transport.upload(request("PUT", url, headers: headers), file: part, progress: progress)
                return try check(response)
            } catch let error as URLError where attempt < 3 && error.code != .cancelled {
                attempt += 1
                try await Task.sleep(for: .seconds(1 << attempt))
            }
        }
    }

    /// Сборку частей сервер не умеет делать «при условии», поэтому версию проверяем сами прямо перед ней.
    private func verify(_ path: String, _ overwrite: Overwrite) async throws {
        guard overwrite != .always else { return }
        let current: RemoteItem?
        do { current = try await item(at: path) } catch CloudError.notFound { current = nil }
        switch overwrite {
        case .always: break
        case .never: if current != nil { throw CloudError.changedOnServer }
        case .ifMatches(let etag): if current?.etag != etag { throw CloudError.changedOnServer }
        }
    }

    private static func etag(_ response: HTTPURLResponse) -> String {
        ETag.normalize(response.value(forHTTPHeaderField: "OC-ETag") ?? response.value(forHTTPHeaderField: "ETag"))
    }

    private static func result(_ response: HTTPURLResponse) -> UploadResult {
        UploadResult(etag: etag(response), fileID: response.value(forHTTPHeaderField: "OC-FileId") ?? "")
    }

    // MARK: OCS и миниатюры

    private struct OCS<T: Decodable>: Decodable {
        struct Body: Decodable { let data: T }
        let ocs: Body
    }

    /// На этом языке сервер присылает готовые фразы: события, уведомления.
    private static let language = "ru"

    func ocs<T: Decodable>(_ type: T.Type, _ method: String, _ path: String, query: [URLQueryItem] = []) async throws -> T {
        let data = try await send(request(method, url("ocs/v2.php/" + path, query: query + [URLQueryItem(name: "format", value: "json")]),
                                          headers: ["Accept": "application/json", "Accept-Language": Self.language]))
        do { return try JSONDecoder().decode(OCS<T>.self, from: data).ocs.data } catch { throw CloudError.badResponse }
    }

    public func userInfo() async throws -> UserInfo {
        struct Reply: Decodable {
            struct Quota: Decodable { let used: Double?; let total: Double? }
            let id: String
            let displayname: String?
            let quota: Quota?
        }
        let reply = try await ocs(Reply.self, "GET", "cloud/user")
        let used = Int64(reply.quota?.used ?? 0)
        var info = UserInfo(id: reply.id, displayName: reply.displayname ?? reply.id, used: used, hasQuota: false)
        if let quota = reply.quota?.total, quota > 0 {
            info.total = Int64(quota)
            info.hasQuota = true
        } else if let free = try? await freeDiskSpace() {
            info.free = free
            info.disk = try? await diskSize(free: free)
            info.total = info.disk ?? used + free
        }
        return info
    }

    /// Сервер перечисляет диски без имён, парами «занято, свободно» в гигабайтах. Нужный узнаём по свободному месту;
    /// Nextcloud показывает его чуть меньшим, потому что держит сто мегабайт про запас.
    private func diskSize(free: Int64) async throws -> Int64? {
        let gigabyte = 1_073_741_824.0
        let disks = try await ocs([[Double]].self, "GET", "apps/serverinfo/api/v1/diskdata")
        let fitting = disks.filter { $0.count == 2 && abs($0[1] - Double(free) / gigabyte) < 0.3 }.map { $0[0] + $0[1] }
        // Два разных диска с одинаковым остатком не различить.
        guard let size = fitting.first, fitting.allSatisfy({ abs($0 - size) < 0.2 }) else { return nil }
        return Int64(size * gigabyte)
    }

    /// Без квоты сервер в профиле пишет «безлимит», а настоящее свободное место на диске знает его страница «Файлы».
    private func freeDiskSpace() async throws -> Int64 {
        struct Reply: Decodable { struct Stats: Decodable { let free: Double }; let data: Stats }
        let data = try await send(request("GET", url("index.php/apps/files/api/v1/stats"), headers: ["Accept": "application/json"]))
        guard let free = try? JSONDecoder().decode(Reply.self, from: data).data.free, free >= 0 else { throw CloudError.badResponse }
        return Int64(free)
    }

    /// Создаёт публичную ссылку на файл или папку (только просмотр).
    public func createPublicLink(_ path: String) async throws -> URL {
        struct Reply: Decodable { let url: URL }
        return try await ocs(Reply.self, "POST", "apps/files_sharing/api/v1/shares", query: [
            URLQueryItem(name: "path", value: "/" + path), URLQueryItem(name: "shareType", value: "3"),
        ]).url
    }

    // MARK: Редакторы документов на сервере

    /// Какие редакторы подключены к серверу (ONLYOFFICE, Nextcloud Text) и что они умеют создавать.
    public func editors() async throws -> OnlineEditors {
        try await ocs(OnlineEditors.self, "GET", "apps/files/api/v1/directEditing")
    }

    /// Одноразовый адрес страницы редактора: вход на ней уже выполнен.
    public func editingPage(_ path: String, editor: String) async throws -> URL {
        try await editingURL("open", [URLQueryItem(name: "path", value: "/" + path), URLQueryItem(name: "editorId", value: editor)])
    }

    /// Создаёт пустой документ и сразу открывает его в редакторе.
    public func createDocument(_ path: String, with creator: OnlineEditors.Creator) async throws -> URL {
        try await editingURL("create", [URLQueryItem(name: "path", value: "/" + path), URLQueryItem(name: "editorId", value: creator.editor),
                                        URLQueryItem(name: "creatorId", value: creator.id)])
    }

    private func editingURL(_ action: String, _ query: [URLQueryItem]) async throws -> URL {
        struct Reply: Decodable { let url: String }
        let reply = try await ocs(Reply.self, "POST", "apps/files/api/v1/directEditing/" + action, query: query)
        guard let url = URL(string: reply.url) else { throw CloudError.badResponse }
        return url
    }

    /// Отзывает пароль приложения при выходе.
    public func revokeAppPassword() async throws {
        try await send(request("DELETE", url("ocs/v2.php/core/apppassword")))
    }

    /// Запрос файла с паролем для системного проигрывателя: он читает только нужные куски.
    public func fileRequest(_ path: String) -> URLRequest { request("GET", fileURL(path)) }

    public func preview(fileID: String, size: Int) async throws -> Data {
        try await send(request("GET", url("index.php/core/preview", query: [
            URLQueryItem(name: "fileId", value: fileID), URLQueryItem(name: "x", value: String(size)),
            URLQueryItem(name: "y", value: String(size)), URLQueryItem(name: "a", value: "1"),
            URLQueryItem(name: "forceIcon", value: "0"),
        ])))
    }
}
