import CloudCore
import CryptoKit
import Foundation
import Network
import Security
import SwiftUI

enum Keychain {
    struct Failure: Error { let status: OSStatus }

    private static func query(_ id: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "app.nextcloudsync.ios", kSecAttrAccount: id]
    }

    static func save(_ password: String, for id: String) throws {
        SecItemDelete(query(id) as CFDictionary)
        var item = query(id)
        item[kSecValueData] = Data(password.utf8)
        // Доступен и в фоне, но не уходит в резервные копии и на другие устройства.
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    static func password(for id: String) -> String? {
        var item = query(id)
        item[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func remove(_ id: String) { SecItemDelete(query(id) as CFDictionary) }
}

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

extension Int64 {
    /// Двоичные единицы, как в веб-интерфейсе сервера: квота «200 ГБ» так и показывается.
    var bytes: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .binary) }
}

func plural(_ count: Int, _ one: String, _ few: String, _ many: String) -> String {
    let tail = count % 100
    let word = switch (tail, count % 10) {
    case (11...14, _): many
    case (_, 1): one
    case (_, 2...4): few
    default: many
    }
    return "\(count.formatted()) \(word)"
}

extension Error {
    var isCancellation: Bool { self is CancellationError || (self as? URLError)?.code == .cancelled }

    var russian: String {
        switch self {
        case let error as CloudError:
            switch error {
            case .badAddress: return "Проверьте адрес сервера: он выглядит как cloud.example.com."
            case .notNextcloud: return "По этому адресу нет сервера Nextcloud. Проверьте адрес."
            case .unauthorized: return "Сервер больше не принимает этот вход. Выйдите на вкладке «Аккаунт» и войдите снова: папки и настройки сохранятся."
            case .forbidden: return "У вас нет прав на это действие."
            case .notFound: return "Этого файла или папки на сервере уже нет."
            case .changedOnServer: return "Файл на сервере успели изменить. Обновите папку и попробуйте ещё раз."
            case .alreadyExists: return "Файл или папка с таким именем уже есть."
            case .locked: return "Файл сейчас занят другим человеком или программой."
            case .noSpace: return "На сервере закончилось место."
            case .maintenance: return "Сервер на обслуживании. Попробуйте позже."
            case .redirected(let address): return "Сервер переехал на другой адрес: \(address). Войдите заново с новым адресом."
            case .untrustedCertificate: return "Сертификат сервера изменился. Если вы его не меняли, не продолжайте. Если меняли, войдите заново."
            case .loginExpired: return "Время на вход вышло. Попробуйте ещё раз."
            case .http(let code): return "Сервер ответил ошибкой \(code)."
            case .badResponse: return "Сервер прислал непонятный ответ."
            }
        case let error as URLError:
            switch error.code {
            case .notConnectedToInternet, .dataNotAllowed: return "Нет интернета."
            case .timedOut: return "Сервер не отвечает."
            case .cannotFindHost, .dnsLookupFailed: return "Сервер с таким адресом не найден."
            case .cannotConnectToHost: return "Не удалось подключиться к серверу."
            case .secureConnectionFailed: return "Сервер не поддерживает защищённое соединение. Если он работает без https, начните адрес с http://"
            case .networkConnectionLost: return "Связь оборвалась. Попробуйте ещё раз."
            default: return error.localizedDescription
            }
        case is Keychain.Failure: return "iPhone не дал сохранить вход в связке ключей."
        default: return localizedDescription
        }
    }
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
        if values.bool(forKey: "tuchkaAutoUpload"), !session.photos.isEnabled { Task { await session.photos.enable(everything: true) } }
    }
}
#endif
