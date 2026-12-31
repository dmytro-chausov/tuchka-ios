import CloudCore
import SwiftUI

@MainActor @Observable
final class AppSettings {
    static let shared = AppSettings()

    struct Storage: Codable, Equatable {
        var used: Int64
        var total: Int64?
        var breakdown: StorageBreakdown?
        /// Нет в настройках прежних сборок.
        var hasQuota: Bool?
        var free: Int64?
        var disk: Int64?

        /// Без квоты считаются только файлы человека: на диске есть и другое.
        var usedTitle: String { hasQuota == false ? "Ваши файлы" : "Занято" }
        var left: Int64? { free ?? total.map { max(0, $0 - used) } }
        /// Корзина, прежние версии, миниатюры и запас файловой системы.
        var service: Int64? {
            guard let disk, let free, disk - free - used > 0 else { return nil }
            return disk - free - used
        }
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: Self { self }
        var title: String { switch self { case .system: "Как в iPhone"; case .light: "Светлая"; case .dark: "Тёмная" } }
        var scheme: ColorScheme? { switch self { case .system: nil; case .light: .light; case .dark: .dark } }
    }

    enum Sorting: String, CaseIterable, Identifiable {
        case name, modified, size
        var id: Self { self }
        var title: String { switch self { case .name: "По имени"; case .modified: "По дате"; case .size: "По размеру" } }
    }

    var accent: Accent { didSet { store.set(accent.rawValue, forKey: "accent") } }
    var appearance: Appearance { didSet { store.set(appearance.rawValue, forKey: "appearance") } }
    var sorting: Sorting { didSet { store.set(sorting.rawValue, forKey: "sorting") } }
    var wifiOnly: Bool { didSet { store.set(wifiOnly, forKey: "wifiOnly") } }
    /// ONLYOFFICE в виде для компьютера: бесплатная версия даёт править только так.
    var desktopEditor: Bool { didSet { store.set(desktopEditor, forKey: "desktopEditor") } }
    /// Снятое камерой приложения сохранять и в «Фото» iPhone.
    var savesToCameraRoll: Bool { didSet { store.set(savesToCameraRoll, forKey: "cameraRoll") } }
    var lockEnabled: Bool { didSet { store.set(lockEnabled, forKey: "lock") } }
    /// Показывать уведомления сервера на экране iPhone.
    var notifies: Bool { didSet { store.set(notifies, forKey: "notifies") } }
    /// Все аккаунты, в которые выполнен вход; `account` — открытый сейчас.
    var accounts: [Account] { didSet { save(accounts, "accounts") } }
    var account: Account? { didSet { save(account, "account") } }
    var storage: Storage? { didSet { save(storage, "storage") } }

    @ObservationIgnored private let store = UserDefaults.standard

    private init() {
        func read<T: Decodable>(_ key: String) -> T? {
            UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        let store = UserDefaults.standard
        accent = store.string(forKey: "accent").flatMap(Accent.init) ?? .emerald
        appearance = store.string(forKey: "appearance").flatMap(Appearance.init) ?? .system
        sorting = store.string(forKey: "sorting").flatMap(Sorting.init) ?? .name
        wifiOnly = store.object(forKey: "wifiOnly") as? Bool ?? true
        desktopEditor = store.object(forKey: "desktopEditor") as? Bool ?? true
        savesToCameraRoll = store.bool(forKey: "cameraRoll")
        lockEnabled = store.bool(forKey: "lock")
        notifies = store.bool(forKey: "notifies")
        let current: Account? = read("account")
        account = current
        // В первых сборках аккаунт был один.
        accounts = read("accounts") ?? [current].compactMap { $0 }
        storage = read("storage")
    }

    private func save(_ value: (some Encodable)?, _ key: String) {
        store.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }
}
