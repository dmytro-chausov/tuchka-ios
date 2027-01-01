import CloudCore
import SwiftUI

@MainActor @Observable
final class AppSettings {
    static let shared = AppSettings()

    struct Storage: Codable, Equatable {
        var used: Int64
        /// Выделенное место; nil — безлимитно.
        var total: Int64?
        var breakdown: StorageBreakdown?
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: Self { self }
        var title: String { switch self { case .system: tr("Как в iPhone"); case .light: tr("Светлая"); case .dark: tr("Тёмная") } }
        var scheme: ColorScheme? { switch self { case .system: nil; case .light: .light; case .dark: .dark } }
    }

    enum Language: String, CaseIterable, Identifiable {
        case system, english = "en", ukrainian = "uk", russian = "ru"
        var id: Self { self }
        /// Каждый язык назван по-своему: так его найдёт и тот, кто не читает на нынешнем.
        var title: String { switch self { case .system: tr("Как в iPhone"); case .english: "English"; case .ukrainian: "Українська"; case .russian: "Русский" } } // не переводится
    }

    enum Sorting: String, CaseIterable, Identifiable {
        case name, modified, size
        var id: Self { self }
        var title: String { switch self { case .name: tr("По имени"); case .modified: tr("По дате"); case .size: tr("По размеру") } }
    }

    var accent: Accent { didSet { store.set(accent.rawValue, forKey: "accent") } }
    var appearance: Appearance { didSet { store.set(appearance.rawValue, forKey: "appearance") } }
    var language: Language { didSet { Words.choose(language == .system ? nil : language.rawValue); SyncEngine.conflictWord = tr("конфликт") } }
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
    var readsPhotoText: Bool { didSet { store.set(readsPhotoText, forKey: "photoText") } }
    /// Папки вкладки «Фото» для каждого аккаунта; нет — всё облако.
    var photoFolders: [String: [String]] { didSet { save(photoFolders, "photoFolders") } }
    var storage: Storage? { didSet { save(storage, "storage") } }

    @ObservationIgnored private let store = UserDefaults.standard

    private init() {
        func read<T: Decodable>(_ key: String) -> T? {
            UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        let store = UserDefaults.standard
        accent = store.string(forKey: "accent").flatMap(Accent.init) ?? .emerald
        appearance = store.string(forKey: "appearance").flatMap(Appearance.init) ?? .system
        language = Words.chosen.flatMap(Language.init) ?? .system
        sorting = store.string(forKey: "sorting").flatMap(Sorting.init) ?? .name
        wifiOnly = store.object(forKey: "wifiOnly") as? Bool ?? true
        desktopEditor = store.object(forKey: "desktopEditor") as? Bool ?? true
        savesToCameraRoll = store.bool(forKey: "cameraRoll")
        lockEnabled = store.bool(forKey: "lock")
        notifies = store.bool(forKey: "notifies")
        readsPhotoText = store.bool(forKey: "photoText")
        let current: Account? = read("account")
        account = current
        // В первых сборках аккаунт был один.
        accounts = read("accounts") ?? [current].compactMap { $0 }
        photoFolders = read("photoFolders") ?? [:]
        storage = read("storage")
    }

    private func save(_ value: (some Encodable)?, _ key: String) {
        store.set(value.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }
}
