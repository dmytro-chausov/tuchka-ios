import CloudCore
import Foundation
import Security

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

/// Что приложение рассказывает своим расширениям: «Поделиться», виджетам и «Файлам».
/// Лежит в связке ключей: она у них общая и без дополнительных разрешений Apple.
struct SharedLogin: Codable {
    var account: Account
    var accent: String
    /// Эти папки расширения не показывают.
    var hidden: [String]

    private static let id = "shared-login"

    static func write(_ login: SharedLogin?) {
        guard let login, let data = try? JSONEncoder().encode(login) else { return Keychain.remove(id) }
        let text = String(decoding: data, as: UTF8.self)
        if Keychain.password(for: id) != text { try? Keychain.save(text, for: id) }
    }

    static func read() -> SharedLogin? {
        Keychain.password(for: id).flatMap { try? JSONDecoder().decode(SharedLogin.self, from: Data($0.utf8)) }
    }

    func client() -> CloudClient? {
        Keychain.password(for: account.id).map { CloudClient(account: account, password: $0, userAgent: "Nextcloud Sync iOS") }
    }

    func shows(_ path: String) -> Bool { !hidden.contains { $0 == path || RemotePath.isInside(path, $0) } }
}

extension Int64 {
    /// Двоичные единицы, как в веб-интерфейсе сервера: квота «200 ГБ» так и показывается.
    var bytes: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .binary) }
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
