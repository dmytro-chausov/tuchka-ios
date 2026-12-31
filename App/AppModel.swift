import CloudCore
import SwiftUI
import UIKit

/// Кто вошёл и что делать, когда приложение открыли или свернули.
@MainActor @Observable
final class AppModel {
    private(set) var session: Session?
    var message: String?

    static let userAgent = "Nextcloud Sync iOS (\(UIDevice.current.model))"

    init() {
        #if DEBUG
        DemoLogin.apply()
        #endif
        restore()
    }

    /// Сразу после перезагрузки телефона связка ключей ещё закрыта, поэтому вход восстанавливаем и при открытии.
    private func restore() {
        guard session == nil, let account = AppSettings.shared.account, let password = Keychain.password(for: account.id) else { return }
        session = Session(account: account, password: password, app: self)
    }

    func signIn(_ account: Account, password: String) throws {
        try Keychain.save(password, for: account.id)
        AppSettings.shared.account = account
        session = Session(account: account, password: password, app: self)
        session?.runAutomatic()
    }

    /// Папки синхронизации и список отправленных фото остаются: после повторного входа всё продолжится с того же места.
    func signOut() async {
        guard let session else { return }
        session.stop()
        BackgroundUploads.shared.cancelAll()
        self.session = nil
        AppSettings.shared.account = nil
        AppSettings.shared.storage = nil
        Keychain.remove(session.account.id)
        session.hidden.forgetPIN()
        Cache.clear()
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
        if let session, session.hidden.isOpen {
            session.hidden.lock()
            session.opener.preview = nil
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
            await session.photos.handOver()
            session.runAutomatic()
            await session.waitUntilIdle()
        } onCancel: {
            Task { @MainActor in session.stop() }
        }
    }

    func show(_ error: Error) {
        guard !error.isCancellation else { return }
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
        opener = FileOpener(client: client)
        hidden = HiddenFolders(account: account.id, folder: folder)
        documents = Documents(client: client)
        uploads.finished = { [weak self] in self?.touch() }
        uploads.failed = { [weak app] in app?.show($0) }
        documents.failed = { [weak app] in app?.show($0) }
        opener.failed = { [weak app] in app?.show($0) }
    }

    private static func dataFolder(for account: Account) -> URL {
        let folder = URL.applicationSupportDirectory.appending(path: "accounts/" + account.id.sha256)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    var isBusy: Bool { photos.isRunning || sync.isRunning || uploads.isRunning }

    func touch() { revision += 1 }

    func runAutomatic() {
        Task { await documents.load() }
        photos.start()
        sync.startAutomatic()
    }

    func stop() {
        photos.stop()
        sync.stop()
        uploads.stop()
        opener.cancel()
    }

    func waitUntilIdle() async {
        await photos.wait()
        await sync.wait()
        await uploads.wait()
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
        perform { [hidden] client in
            try await client.move(item.path, to: path)
            if item.isFolder { await hidden.moved(item.path, to: path) }
        }
    }

    func shareLink(for item: RemoteItem) {
        Task {
            do { opener.share = SharedURL(url: try await client.createPublicLink(item.path)) } catch { app?.show(error) }
        }
    }
}
