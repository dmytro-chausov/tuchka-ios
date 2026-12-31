import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Разбирает ответ 207 Multi-Status в список файлов.
final class MultiStatusParser: NSObject, XMLParserDelegate {
    /// Один ответ как есть: адрес и свойства, которые сервер отдал.
    struct Entry {
        var href = ""
        var values: [String: String] = [:]
        var isFolder = false

        /// Последняя часть адреса: имя в корзине, номер версии.
        var name: String {
            let last = href.split(separator: "/").last.map(String.init) ?? ""
            return last.removingPercentEncoding ?? last
        }
    }

    private var entries: [Entry] = []
    private var draft: Entry?
    private var pending: [String: String] = [:]
    private var pendingFolder = false
    private var status = ""
    private var text = ""
    private var isComplete = false

    /// `rootPath` — раскодированный путь корня хранилища, например «/remote.php/dav/files/user».
    static func parse(_ data: Data, rootPath: String) throws -> [RemoteItem] {
        try entries(data).compactMap { makeItem($0, rootPath: rootPath) }
    }

    static func entries(_ data: Data) throws -> [Entry] {
        let delegate = MultiStatusParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        // Обрезанный ответ нельзя принять за полный список: синхронизация решила бы, что файлы удалены.
        guard parser.parse(), delegate.isComplete else { throw CloudError.badResponse }
        return delegate.entries
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        text = ""
        switch name {
        case "response": draft = Entry()
        case "propstat": pending = [:]; pendingFolder = false; status = ""
        case "collection": pendingFolder = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        switch name {
        case "href" where draft != nil && draft!.href.isEmpty: draft!.href = value
        case "multistatus": isComplete = true
        case "status": status = value
        case "propstat":
            if status.contains(" 200") {
                draft?.values.merge(pending) { $1 }
                if pendingFolder { draft?.isFolder = true }
            }
        case "response":
            if let draft { entries.append(draft) }
            draft = nil
        default: pending[name] = value
        }
    }

    private static func makeItem(_ draft: Entry, rootPath: String) -> RemoteItem? {
        guard let path = relativePath(href: draft.href, rootPath: rootPath) else { return nil }
        let v = draft.values
        let files = v["contained-file-count"].flatMap { Int($0) }, folders = v["contained-folder-count"].flatMap { Int($0) }
        return RemoteItem(
            path: path, isFolder: draft.isFolder,
            etag: ETag.normalize(v["getetag"]), fileID: v["fileid"] ?? "",
            size: Int64(v["size"] ?? v["getcontentlength"] ?? "") ?? 0,
            modified: HTTPDate.parse(v["getlastmodified"] ?? "") ?? .distantPast,
            contentType: v["getcontenttype"] ?? "", permissions: v["permissions"] ?? "",
            isFavorite: v["favorite"] == "1", hasPreview: v["has-preview"] == "true",
            childCount: files == nil && folders == nil ? nil : (files ?? 0) + (folders ?? 0))
    }

    /// Каждая часть пути раскодируется отдельно, чтобы «%2F» или «..» в имени не увели за пределы папки.
    static func relativePath(href: String, rootPath: String) -> String? {
        var raw = href
        if let scheme = raw.range(of: "://") {
            guard let slash = raw[scheme.upperBound...].firstIndex(of: "/") else { return nil }
            raw = String(raw[slash...])
        }
        let parts = raw.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        let root = rootPath.split(separator: "/").map(String.init)
        guard parts.count >= root.count, Array(parts.prefix(root.count)) == root else { return nil }
        let rest = parts.dropFirst(root.count)
        guard rest.allSatisfy(RemotePath.isSafeName) else { return nil }
        return rest.joined(separator: "/")
    }
}

enum ETag {
    static func normalize(_ value: String?) -> String {
        var tag = (value ?? "").trimmingCharacters(in: .whitespaces)
        if tag.hasPrefix("W/") { tag.removeFirst(2) }
        tag = tag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        if tag.hasSuffix("-gzip") { tag.removeLast(5) } // так помечает Apache при сжатии
        return tag
    }
}

enum HTTPDate {
    static func parse(_ string: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: string)
    }
}

extension String {
    var xmlEscaped: String {
        replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
