import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Удалённый файл или папка в корзине сервера.
public struct TrashItem: Sendable, Identifiable, Hashable {
    /// Имя внутри корзины, вида «отчёт.pdf.d1767190000».
    public let id: String
    public let name: String
    /// Где лежал до удаления.
    public let originalPath: String
    public let deleted: Date
    public let isFolder: Bool
    public let size: Int64
    public let fileID: String
    public let contentType: String
}

/// Прежняя версия файла.
public struct FileVersion: Sendable, Identifiable, Hashable {
    public let id: String
    public let modified: Date
    public let size: Int64
    /// Подпись, которую человек дал версии на сервере.
    public let label: String
}

public struct FileComment: Sendable, Identifiable, Hashable {
    public let id: String
    public let author: String
    public let authorName: String
    public let text: String
    public let created: Date
}

extension CloudClient {
    private var user: String { RemotePath.encode(component: account.userID) }

    private func entries(_ method: String, _ address: URL, headers: [String: String] = [:], properties: String) async throws -> [MultiStatusParser.Entry] {
        let body = #"<?xml version="1.0"?><d:propfind \#(Self.namespaces)><d:prop>\#(properties)</d:prop></d:propfind>"#
        return try MultiStatusParser.entries(try await send(request(method, address, headers: headers, body: body)))
    }

    // MARK: Недавние

    /// Файлы, изменённые последними, со всего облака.
    public func recent(limit: Int = 100) async throws -> [RemoteItem] {
        try await search(where: "<d:not><d:is-collection/></d:not>", select: Self.properties, offset: 0, limit: limit)
    }

    // MARK: Корзина

    private func trashURL(_ id: String = "") -> URL {
        url("remote.php/dav/trashbin/\(user)/trash" + (id.isEmpty ? "" : "/" + RemotePath.encode(component: id)))
    }

    /// Содержимое корзины, недавно удалённое сверху.
    public func trash() async throws -> [TrashItem] {
        try await entries("PROPFIND", trashURL(), headers: ["Depth": "1"], properties: """
        <nc:trashbin-filename/><nc:trashbin-original-location/><nc:trashbin-deletion-time/>\
        <d:resourcetype/><d:getcontenttype/><d:getcontentlength/><oc:size/><oc:fileid/>
        """).compactMap { entry in
            let v = entry.values
            guard let name = v["trashbin-filename"], !name.isEmpty else { return nil } // сама корзина
            return TrashItem(id: entry.name, name: name, originalPath: v["trashbin-original-location"] ?? name,
                             deleted: Date(timeIntervalSince1970: Double(v["trashbin-deletion-time"] ?? "") ?? 0),
                             isFolder: entry.isFolder, size: Int64(v["size"] ?? v["getcontentlength"] ?? "") ?? 0,
                             fileID: v["fileid"] ?? "", contentType: v["getcontenttype"] ?? "")
        }.sorted { $0.deleted > $1.deleted }
    }

    /// Возвращает на прежнее место. Если оно занято, сервер сам добавит к имени пометку.
    public func restore(_ item: TrashItem) async throws {
        let target = url("remote.php/dav/trashbin/\(user)/restore/" + RemotePath.encode(component: item.id))
        try await send(request("MOVE", trashURL(item.id), headers: ["Destination": target.absoluteString]))
    }

    public func deleteForever(_ item: TrashItem) async throws { try await send(request("DELETE", trashURL(item.id))) }

    public func emptyTrash() async throws { try await send(request("DELETE", trashURL())) }

    // MARK: Версии

    private func versionURL(_ fileID: String, _ id: String = "") -> URL {
        url("remote.php/dav/versions/\(user)/versions/\(RemotePath.encode(component: fileID))" + (id.isEmpty ? "" : "/" + RemotePath.encode(component: id)))
    }

    /// Прежние версии, новые сверху. Нынешняя в список не входит.
    public func versions(of item: RemoteItem) async throws -> [FileVersion] {
        let all = try await entries("PROPFIND", versionURL(item.fileID), headers: ["Depth": "1"], properties:
            "<d:getlastmodified/><d:getcontentlength/><d:resourcetype/><nc:version-label/>")
        return all.filter { !$0.isFolder }.map {
            FileVersion(id: $0.name, modified: HTTPDate.parse($0.values["getlastmodified"] ?? "") ?? .distantPast,
                        size: Int64($0.values["getcontentlength"] ?? "") ?? 0, label: $0.values["version-label"] ?? "")
        }
        .filter { Int64($0.modified.timeIntervalSince1970) != Int64(item.modified.timeIntervalSince1970) }
        .sorted { $0.modified > $1.modified }
    }

    /// Делает версию нынешней; то, что было до этого, само становится прежней версией.
    public func restore(_ version: FileVersion, of item: RemoteItem) async throws {
        let target = url("remote.php/dav/versions/\(user)/restore/target")
        try await send(request("MOVE", versionURL(item.fileID, version.id), headers: ["Destination": target.absoluteString]))
    }

    public func download(_ version: FileVersion, of item: RemoteItem, to destination: URL, progress: ProgressHandler? = nil) async throws {
        try await download(request("GET", versionURL(item.fileID, version.id)), to: destination, progress: progress)
    }

    // MARK: Комментарии

    private func commentsURL(_ fileID: String, _ id: String = "") -> URL {
        url("remote.php/dav/comments/files/\(RemotePath.encode(component: fileID))" + (id.isEmpty ? "" : "/" + RemotePath.encode(component: id)))
    }

    /// Последние комментарии, новые сверху.
    public func comments(on item: RemoteItem, limit: Int = 100) async throws -> [FileComment] {
        let body = #"<?xml version="1.0"?><oc:filter-comments \#(Self.namespaces)><oc:limit>\#(limit)</oc:limit><oc:offset>0</oc:offset></oc:filter-comments>"#
        return try MultiStatusParser.entries(try await send(request("REPORT", commentsURL(item.fileID), body: body))).map {
            let v = $0.values
            return FileComment(id: v["id"] ?? $0.name, author: v["actorId"] ?? "", authorName: v["actorDisplayName"] ?? v["actorId"] ?? "",
                               text: v["message"] ?? "", created: HTTPDate.parse(v["creationDateTime"] ?? "") ?? .distantPast)
        }
    }

    public func addComment(_ text: String, on item: RemoteItem) async throws {
        let body = String(decoding: try JSONEncoder().encode(["actorType": "users", "verb": "comment", "message": text]), as: UTF8.self)
        try await send(request("POST", commentsURL(item.fileID), headers: ["Content-Type": "application/json"], body: body))
    }

    public func deleteComment(_ comment: FileComment, on item: RemoteItem) async throws {
        try await send(request("DELETE", commentsURL(item.fileID, comment.id)))
    }
}
