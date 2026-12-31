import Foundation

public enum LocalScanner {
    /// Служебные файлы системы и имена, которые сервер не принимает. Их не трогаем ни с одной стороны.
    public static func isIgnored(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == ".ds_store" || lower.hasPrefix("._") || lower == ".trash" || lower == ".trashes"
            || lower == ".htaccess" || lower.hasSuffix(".part") || lower.hasSuffix(".filepart")
            || lower.hasPrefix(".tuchka-") || lower.contains(".sb-") || !RemotePath.isSafeName(name)
    }

    public static func isIgnored(path: String) -> Bool {
        path.split(separator: "/").contains { isIgnored(String($0)) }
    }

    /// Ошибка чтения любой папки прерывает обход: неполный список выглядел бы как удаление файлов.
    public static func scan(_ root: URL) throws -> [String: LocalEntry] {
        var result: [String: LocalEntry] = [:]
        func visit(_ folder: URL, _ prefix: String) throws {
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where !isIgnored(name) {
                try Task.checkCancellation()
                let url = folder.appending(path: name)
                guard let entry = try stat(url) else { continue }
                let path = RemotePath.join(prefix, name)
                result[path] = entry
                if entry.isFolder { try visit(url, path) }
            }
        }
        try visit(root, "")
        return result
    }

    /// nil — файла нет или это ссылка/сокет, которые не синхронизируем.
    public static func stat(_ url: URL) throws -> LocalEntry? {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: url.path) } catch CocoaError.fileReadNoSuchFile { return nil }
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory?: return LocalEntry(isFolder: true)
        case .typeRegular?:
            return LocalEntry(isFolder: false, size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
                              modified: (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        default: return nil
        }
    }
}
