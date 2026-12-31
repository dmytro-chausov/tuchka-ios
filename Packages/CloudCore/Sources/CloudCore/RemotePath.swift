import Foundation

/// Путь внутри хранилища пользователя: без ведущего и замыкающего «/», корень — пустая строка.
public enum RemotePath {
    public static func join(_ parent: String, _ name: String) -> String {
        if parent.isEmpty { return name }
        if name.isEmpty { return parent }
        return parent + "/" + name
    }

    public static func name(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? ""
    }

    public static func parent(_ path: String) -> String {
        path.split(separator: "/").dropLast().joined(separator: "/")
    }

    public static func isInside(_ path: String, _ folder: String) -> Bool {
        folder.isEmpty ? !path.isEmpty : path.hasPrefix(folder + "/")
    }

    /// Имя, которое можно безопасно создать на диске. Имена приходят с сервера, поэтому «..» и «/» недопустимы.
    public static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    private static let allowed: CharacterSet = {
        var set = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        set.insert(charactersIn: "-._~")
        return set
    }()

    public static func encode(component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: allowed) ?? component
    }

    public static func encode(_ path: String) -> String {
        path.split(separator: "/").map { encode(component: String($0)) }.joined(separator: "/")
    }

    /// «отчёт.pdf» → «отчёт (2).pdf»
    public static func adding(suffix: String, to name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "\(name) (\(suffix))" }
        return "\(name[..<dot]) (\(suffix))\(name[dot...])"
    }
}
