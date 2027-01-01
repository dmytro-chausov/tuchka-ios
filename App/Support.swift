import CloudCore
import CryptoKit
import Foundation
import Network
import Security
import SwiftUI

/// Скачанные файлы, миниатюры и списки папок. iOS может очистить это место сама.
enum Cache {
    static let folder = URL.cachesDirectory.appending(path: "cloud")

    static func url(_ kind: String, _ key: String) -> URL { folder.appending(path: kind).appending(path: key.sha256) }

    static func size() async -> Int64 {
        await Task.detached {
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            var total: Int64 = 0
            while let url = files?.nextObject() as? URL {
                total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
            return total
        }.value
    }

    static func clear() { try? FileManager.default.removeItem(at: folder) }

    static func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

final class NetworkState: @unchecked Sendable {
    static let shared = NetworkState()
    private let monitor = NWPathMonitor()
    private init() { monitor.start(queue: .global(qos: .utility)) }

    /// Сразу после запуска состояние сети ещё неизвестно, поэтому немного ждём.
    func allowsAutomaticTransfer(wifiOnly: Bool) async -> Bool {
        for _ in 0..<10 where monitor.currentPath.status != .satisfied { try? await Task.sleep(for: .milliseconds(200)) }
        let path = monitor.currentPath
        return path.status == .satisfied && !(wifiOnly && path.isExpensive)
    }
}

extension String {
    var sha256: String { SHA256.hash(data: Data(utf8)).map { String(format: "%02x", $0) }.joined() }
}

func plural(_ count: Int, _ one: String, _ few: String, _ many: String) -> String {
    if Words.current == "en" { return "\(count.formatted()) \(count == 1 ? one : many)" }
    let tail = count % 100
    let word = switch (tail, count % 10) {
    case (11...14, _): many
    case (_, 1): one
    case (_, 2...4): few
    default: many
    }
    return "\(count.formatted()) \(word)"
}

#if DEBUG
/// Вход без браузера для проверки экранов в симуляторе. В установочный файл не попадает.
enum DemoLogin {
    @MainActor static func apply() {
        let values = UserDefaults.standard
        guard let server = values.string(forKey: "tuchkaServer").flatMap(URL.init(string:)),
              let user = values.string(forKey: "tuchkaUser"), let password = values.string(forKey: "tuchkaPassword") else { return }
        let account = Account(server: server, loginName: user, userID: user, displayName: values.string(forKey: "tuchkaName") ?? user)
        do { try Keychain.save(password, for: account.id) } catch { print("tuchka keychain", error) }
        AppSettings.shared.account = account
    }

    @MainActor static func act(_ session: Session) {
        let values = UserDefaults.standard
        if let folder = values.string(forKey: "tuchkaSync") { session.sync.add(remote: folder) }
        let count = values.integer(forKey: "tuchkaUpload")
        if count > 0, session.uploads.items.isEmpty {
            let folder = URL.temporaryDirectory
            let files = (1...count).map { folder.appending(path: "video-\($0).mov") }
            // Последнего файла нет: видно, как выглядит неудача.
            for file in files.dropLast() { try? Data(count: 60_000_000).write(to: file) }
            session.uploads.add(files: files, to: "")
        }
        if values.bool(forKey: "tuchkaAutoUpload"), !session.photos.isEnabled { Task { await session.photos.enable(everything: true) } }
    }
}
#endif
