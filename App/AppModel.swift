import CloudCore
import SwiftUI
import UIKit
import WidgetKit

/// Кто вошёл и что делать, когда приложение открыли или свернули.
@MainActor @Observable
final class AppModel {
    private(set) var session: Session?
    var message: String?
    /// Команда Siri просит открыть сканер для этой папки.
    var scanFolder: ScanFolder?

    struct ScanFolder: Identifiable { let path: String; var id: String { path } }

    /// Для команд Siri: они приходят мимо экранов.
    private(set) static weak var current: AppModel?

    static let userAgent = "Nextcloud Sync iOS (\(UIDevice.current.model))"

    init() {
        #if DEBUG
        DemoLogin.apply()
        #endif
        SyncEngine.conflictWord = tr("конфликт")
        restore()
        Self.current = self
    }

    /// Сразу после перезагрузки телефона связка ключей ещё закрыта, поэтому вход восстанавливаем и при открытии.
    private func restore() {
        guard session == nil, let account = AppSettings.shared.account, let password = Keychain.password(for: account.id) else { return }
        session = Session(account: account, password: password, app: self)
    }

    func signIn(_ account: Account, password: String) throws {
        try Keychain.save(password, for: account.id)
        let settings = AppSettings.shared
        settings.accounts = settings.accounts.filter { $0.id != account.id } + [account]
        open(account, password: password)
    }

    private func open(_ account: Account, password: String) {
        session?.stop()
        session?.hidden.lock()
        AppSettings.shared.account = account
        AppSettings.shared.storage = nil
        // В «Файлах» остаётся прежний аккаунт, поэтому их надо включить заново.
        Task { await PhoneFiles.turnOff() }
        session = Session(account: account, password: password, app: self)
        session?.runAutomatic()
    }

    /// Автозагрузка и синхронизация идут только в открытом аккаунте.
    func switchTo(_ account: Account) {
        guard account.id != session?.account.id else { return }
        guard let password = Keychain.password(for: account.id) else {
            message = tr("Ключ этого аккаунта потерян. Войдите в него заново.")
            AppSettings.shared.accounts.removeAll { $0.id == account.id }
            return
        }
        open(account, password: password)
    }

    /// Папки синхронизации и список отправленных фото остаются: после повторного входа всё продолжится с того же места.
    func signOut() async {
        guard let session else { return }
        session.stop()
        BackgroundUploads.shared.cancelAll()
        self.session = nil
        AppSettings.shared.account = nil
        AppSettings.shared.accounts.removeAll { $0.id == session.account.id }
        AppSettings.shared.storage = nil
        Keychain.remove(session.account.id)
        SharedLogin.write(nil)
        WidgetCenter.shared.reloadAllTimelines()
        await PhoneFiles.turnOff()
        session.hidden.forgetPIN()
        Cache.clear()
        if let next = AppSettings.shared.accounts.first { switchTo(next) }
        try? await session.client.revokeAppPassword()
    }

    func becameActive() {
        restore()
        #if DEBUG
        if let session { DemoLogin.act(session) }
        #endif
        session?.runAutomatic()
    }

    /// iOS даёт около полуминуты, чтобы закончить начатое.
    func wentToBackground() {
        session?.tellExtensions()
        if let session, session.hidden.isOpen {
            session.hidden.lock()
            session.opener.preview = nil
            session.opener.player.close()
            session.opener.film = nil
            session.opener.photo = nil
            session.opener.archive = nil
            session.opener.floating?.stop()
            session.opener.floating = nil
        }
        guard let session, session.isBusy || session.photos.isEnabled else { return }
        var id = UIBackgroundTaskIdentifier.invalid
        let finish = { @MainActor in
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        id = UIApplication.shared.beginBackgroundTask { MainActor.assumeIsolated { finish() } }
        Task {
            await session.photos.handOver()
            await session.waitUntilIdle()
            finish()
        }
    }

    func backgroundRefresh() async {
        restore()
        guard let session else { return }
        await withTaskCancellationHandler {
            await session.notices.load()
            await session.photos.handOver()
            session.runAutomatic()
            await session.waitUntilIdle()
        } onCancel: {
            Task { @MainActor in session.stopTransfers() }
        }
    }

    func show(_ error: Error) {
        guard !error.isCancellation else { return }
        Journal.shared.write(tr("Действие"), error)
        message = error.russian
    }
}

/// Всё, что живёт, пока человек вошёл в свой аккаунт.
@MainActor @Observable
final class Session {
    let account: Account
    let client: CloudClient
    let photos: PhotoUploader
    let sync: SyncStore
    let uploads: UploadQueue
    let opener: FileOpener
    let hidden: HiddenFolders
    let documents: Documents
    let offline: OfflineStore
    let notices: Notices
    let music: MusicPlayer
    let photoText: PhotoText
    let contacts: ContactsBackup
    /// Открытое окно «Доступ, версии, комментарии».
    var details: Details?

    struct Details: Identifiable {
        let item: RemoteItem
        let page: DetailsView.Page
        var id: String { item.id + page.rawValue }
    }

    /// Меняется после любой правки на сервере, открытые папки перечитываются.
    private(set) var revision = 0
    @ObservationIgnored private weak var app: AppModel?

    init(account: Account, password: String, app: AppModel) {
        self.account = account
        self.app = app
        client = CloudClient(account: account, password: password, userAgent: AppModel.userAgent)
        let folder = Self.dataFolder(for: account)
        photos = PhotoUploader(client: client, folder: folder)
        sync = SyncStore(client: client, folder: folder)
        uploads = UploadQueue(client: client)
        offline = OfflineStore(client: client, folder: folder)
        opener = FileOpener(client: client, offline: offline)
        hidden = HiddenFolders(account: account.id, folder: folder)
        documents = Documents(client: client)
        notices = Notices(client: client)
        music = MusicPlayer(client: client, offline: offline)
        photoText = PhotoText(client: client, folder: folder)
        contacts = ContactsBackup(client: client, folder: folder)
        offline.isHidden = { [weak hidden] in hidden?.covers($0) ?? false }
        hidden.changed = { [weak offline] in offline?.arrange() }
        offline.arrange()
        music.failed = { [weak app] in app?.show($0) }
        opener.willPlay = { [weak self] in self?.music.pause() }
        uploads.finished = { [weak self] in self?.touch() }
        documents.failed = { [weak app] in app?.show($0) }
        opener.changed = { [weak self] in self?.touch() }
        opener.failed = { [weak app] in app?.show($0) }
    }

    private static func dataFolder(for account: Account) -> URL {
        let folder = URL.applicationSupportDirectory.appending(path: "accounts/" + account.id.sha256)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    var isBusy: Bool { photos.isRunning || sync.isRunning || uploads.isRunning || offline.isRunning }

    func touch() {
        revision += 1
        PhoneFiles.refresh()
    }

    /// Скрытые папки в архив не попадают, пока их не открыли пин-кодом.
    func compress(_ items: [RemoteItem]) {
        opener.compress(items, skipping: hidden.isOpen ? [] : Set(hidden.folders.map(\.path)))
    }

    func refreshStorage() async {
        guard let info = try? await client.userInfo() else { return }
        let settings = AppSettings.shared, old = settings.storage
        // Пока ждали ответа, могли открыть другой аккаунт.
        guard settings.account?.id == account.id else { return }
        settings.storage = .init(used: info.used, total: info.total, breakdown: old?.breakdown)
        // Подсчёт фото и видео тяжёлый для сервера, без изменений его не повторяем.
        if old?.breakdown == nil || old?.used != info.used, let breakdown = try? await client.storageBreakdown(), settings.account?.id == account.id {
            settings.storage?.breakdown = breakdown
        }
    }

    /// Вход для «Поделиться», виджетов и «Файлов».
    func tellExtensions() {
        SharedLogin.write(.init(account: account, accent: AppSettings.shared.accent.rawValue, hidden: hidden.folders.map(\.path), language: Words.chosen))
        WidgetCenter.shared.reloadAllTimelines()
    }

    func runAutomatic() {
        tellExtensions()
        Task { await documents.load() }
        Task { await notices.load() }
        uploads.resume()
        photos.start()
        sync.startAutomatic()
        offline.refresh(automatic: true)
        photoText.start(automatic: true)
        contacts.startAutomatic()
        SiriCommands.updateAppShortcutParameters()
    }

    /// Всё, кроме музыки и видео: их слушают и при свёрнутом приложении.
    func stopTransfers() {
        photos.stop()
        sync.stop()
        uploads.pause()
        offline.stop()
        photoText.stop()
        contacts.stop()
        opener.cancel()
    }

    func stop() {
        stopTransfers()
        music.stop()
        opener.player.close()
        opener.floating?.stop()
        opener.floating = nil
    }

    func waitUntilIdle() async {
        await photos.wait()
        await sync.wait()
        await uploads.wait()
        await offline.wait()
    }

    /// Правка на сервере: ошибку показываем, успех обновляет списки.
    func perform(_ work: @escaping (CloudClient) async throws -> Void) {
        Task {
            do {
                try await work(client)
                touch()
            } catch {
                app?.show(error)
                touch()
            }
        }
    }

    /// Перенос и переименование: скрытая папка остаётся скрытой и на новом месте.
    func move(_ item: RemoteItem, to path: String) {
        perform { [hidden, offline] client in
            try await client.move(item.path, to: path)
            await offline.moved(item, to: path)
            if item.isFolder { await hidden.moved(item.path, to: path) }
        }
    }

    func moveAll(_ items: [RemoteItem], to folder: String) {
        perform { [hidden, offline] client in
            for item in items {
                let path = RemotePath.join(folder, item.name)
                try await client.move(item.path, to: path)
                await offline.moved(item, to: path)
                if item.isFolder { await hidden.moved(item.path, to: path) }
            }
        }
    }

    func shareLink(for item: RemoteItem) {
        Task {
            do {
                // Ссылка уже могла быть: вторую без нужды не плодим.
                let known = try? await client.shares(of: item.path).first { $0.kind == .link && $0.link != nil }
                let link = if let known { known } else { try await client.createLink(item.path) }
                if let url = link.link { opener.share = SharedURL(url: url) }
            } catch { app?.show(error) }
        }
    }
}
