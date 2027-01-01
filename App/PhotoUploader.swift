import CloudCore
import Photos
import SwiftUI

/// Сам отправляет новые фото и видео с iPhone на сервер, обычно в папку «Фото с iPhone/год/месяц».
@MainActor @Observable
final class PhotoUploader: NSObject {
    private struct State: Codable {
        var enabled = false
        var includesVideos = true
        /// Уже на сервере.
        var uploaded: Set<String> = []
        /// Были на телефоне до включения, и человек решил их не отправлять.
        var skipped: Set<String> = []
        var lastFinished: Date?
        /// Отданы самой iOS: сколько файлов снимка ещё в пути.
        var handedOver: [String: Int]? = [:]
        var options: PhotoOptions?
        /// Загружены при включённом удалении: о них ещё надо спросить.
        var toDelete: Set<String>?
    }

    private var state: State { didSet { if state.enabled != oldValue.enabled || state.includesVideos != oldValue.includesVideos { save() } } }
    private(set) var remaining = 0
    private(set) var total = 0
    private(set) var progress = 0.0
    private(set) var currentName: String?
    private(set) var problem: String?
    private(set) var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private(set) var isRunning = false
    @ObservationIgnored private var task: Task<Void, Never>? { didSet { isRunning = task != nil } }
    @ObservationIgnored private var again = false
    @ObservationIgnored private var observing = false
    private let client: CloudClient
    private let file: URL

    init(client: CloudClient, folder: URL) {
        self.client = client
        file = folder.appending(path: "photos.json")
        state = (try? JSONDecoder().decode(State.self, from: Data(contentsOf: file))) ?? State()
        super.init()
        BackgroundUploads.shared.finished = { [weak self] asset, ok in self?.handedOverFinished(asset, ok) }
        Task {
            // iOS могла отменить передачи без нас (например, приложение смахнули): такие снимки отправим сами.
            let alive = await BackgroundUploads.shared.pendingAssets()
            state.handedOver = state.handedOver?.filter { alive.contains($0.key) }
            save()
        }
    }

    private func handedOverFinished(_ asset: String, _ ok: Bool) {
        guard let left = state.handedOver?[asset] else { return }
        if !ok {
            state.handedOver?[asset] = nil
        } else if left <= 1 {
            state.handedOver?[asset] = nil
            markUploaded(asset)
        } else {
            state.handedOver?[asset] = left - 1
        }
        save()
    }

    /// Приложение сворачивают: оставшиеся снимки отдаём iOS, она закончит без нас.
    func handOver() async {
        // Самоподписанный сертификат фоновая сессия без приложения не проверит.
        guard state.enabled, client.account.trustedCertificate == nil, authorization == .authorized || authorization == .limited else { return }
        task?.cancel()
        await task?.value
        var folders = Set<String>()
        for asset in pendingAssets().prefix(100) {
            guard !Task.isCancelled, task == nil else { return }
            do {
                let folder = try await prepareFolder(for: asset, &folders)
                var ready: [(url: URL, name: String)] = []
                for (resource, name) in files(of: asset) { ready.append((try await export(resource), name)) }
                guard !Task.isCancelled, !ready.isEmpty else { return ready.forEach { try? FileManager.default.removeItem(at: $0.url) } }
                state.handedOver = (state.handedOver ?? [:]).merging([asset.localIdentifier: ready.count]) { $1 }
                save()
                for file in ready {
                    let request = client.backgroundUploadRequest(to: "\(folder)/\(file.name)", modified: asset.creationDate)
                    BackgroundUploads.shared.send(request, file: file.url, asset: asset.localIdentifier, wifiOnly: AppSettings.shared.wifiOnly)
                }
            } catch { return Journal.shared.write(tr("Фото в фоне"), error) }
        }
    }

    var isEnabled: Bool { state.enabled }
    /// Снимки, которые досылает сама iOS.
    var handedOverCount: Int { state.handedOver?.count ?? 0 }
    var uploadedCount: Int { state.uploaded.count }
    var hasSkipped: Bool { !state.skipped.isEmpty }
    var lastFinished: Date? { state.lastFinished }
    var includesVideos: Bool {
        get { state.includesVideos }
        set { state.includesVideos = newValue; if newValue { start() } }
    }

    var options: PhotoOptions {
        get {
            var options = state.options ?? PhotoOptions()
            // Папку по умолчанию называем на языке приложения, но только до первого включения: потом она уже есть на сервере.
            if options.folder == nil, !state.enabled, state.uploaded.isEmpty { options.folder = tr("Фото с iPhone") }
            return options
        }
        set {
            state.options = newValue
            if !newValue.deletesUploaded { state.toDelete = nil }
            save()
        }
    }

    private func markUploaded(_ asset: String) {
        state.uploaded.insert(asset)
        if options.deletesUploaded { state.toDelete = (state.toDelete ?? []).union([asset]) }
        save()
    }

    /// Удаляет только iPhone и только после ответа человека в его собственном окне. Отказ запоминаем и больше не спрашиваем о тех же снимках.
    private func offerDeletion() async {
        guard options.deletesUploaded, let ids = state.toDelete, !ids.isEmpty, UIApplication.shared.applicationState == .active else { return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
        if assets.count > 0 { try? await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) } }
        state.toDelete = state.toDelete?.subtracting(ids)
        save()
    }

    /// - Parameter everything: отправить и то, что уже есть на телефоне.
    func enable(everything: Bool) async {
        authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else {
            problem = tr("Нет доступа к фото. Его можно дать в настройках iPhone.")
            return
        }
        problem = nil
        state.skipped = everything ? [] : Set(allAssets().map(\.localIdentifier)).subtracting(state.uploaded)
        state.options = options
        state.enabled = true
        save()
        start()
    }

    func disable() {
        state.enabled = false
        problem = nil
        stop()
        state.handedOver = [:]
        BackgroundUploads.shared.cancelAll()
        save()
    }

    func uploadSkipped() {
        state.skipped = []
        save()
        start()
    }

    func start(manually: Bool = false) {
        guard state.enabled else { return }
        guard task == nil else { again = true; return }
        authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else {
            problem = tr("Нет доступа к фото. Его можно дать в настройках iPhone.")
            return
        }
        if !observing {
            observing = true
            PHPhotoLibrary.shared().register(self)
        }
        task = Task {
            repeat {
                again = false
                await run(manually: manually)
                if !Task.isCancelled { await offerDeletion() }
            } while again && !Task.isCancelled
            currentName = nil
            task = nil
        }
    }

    func stop() { task?.cancel() }
    func wait() async { await task?.value }

    private func allAssets() -> [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        func list(_ found: PHFetchResult<PHAsset>) -> [PHAsset] { found.objects(at: IndexSet(integersIn: 0..<found.count)) }
        let chosen = self.options.albumIDs
        guard !chosen.isEmpty else { return list(PHAsset.fetchAssets(with: options)) }
        // Один снимок может лежать в нескольких альбомах.
        var seen = Set<String>(), result: [PHAsset] = []
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: chosen, options: nil).enumerateObjects { album, _, _ in
            result += list(PHAsset.fetchAssets(in: album, options: options)).filter { seen.insert($0.localIdentifier).inserted }
        }
        return result
    }

    struct Album: Identifiable {
        let id: String
        let title: String
        let count: Int
    }

    /// Альбомы, которые человек создал сам, и несколько готовых: избранное, снимки экрана.
    func albums() -> [Album] {
        guard [.authorized, .limited].contains(PHPhotoLibrary.authorizationStatus(for: .readWrite)) else { return [] }
        var result: [Album] = []
        func add(_ found: PHFetchResult<PHAssetCollection>) {
            found.enumerateObjects { album, _, _ in
                let count = PHAsset.fetchAssets(in: album, options: nil).count
                if count > 0 { result.append(Album(id: album.localIdentifier, title: album.localizedTitle ?? tr("Альбом"), count: count)) }
            }
        }
        for type in [PHAssetCollectionSubtype.smartAlbumFavorites, .smartAlbumScreenshots, .smartAlbumSelfPortraits, .smartAlbumLivePhotos, .smartAlbumVideos] {
            add(PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: type, options: nil))
        }
        add(PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil))
        return result
    }

    func setAlbums(_ ids: [String]) {
        options.albums = ids.isEmpty ? nil : ids
        start()
    }

    private func pendingAssets() -> [PHAsset] {
        allAssets().filter {
            !state.uploaded.contains($0.localIdentifier) && !state.skipped.contains($0.localIdentifier)
                && state.handedOver?[$0.localIdentifier] == nil
                && ($0.mediaType == .image || ($0.mediaType == .video && state.includesVideos))
        }
    }

    private func run(manually: Bool) async {
        let pending = pendingAssets()
        remaining = pending.count
        total = pending.count
        problem = nil
        guard !pending.isEmpty else {
            state.lastFinished = .now
            return save()
        }
        guard manually ? true : await NetworkState.shared.allowsAutomaticTransfer(wifiOnly: AppSettings.shared.wifiOnly) else {
            problem = AppSettings.shared.wifiOnly ? tr("Жду Wi‑Fi") : tr("Жду интернет")
            return
        }

        var folders = Set<String>()
        var failures = 0
        for asset in pending {
            guard !Task.isCancelled, state.enabled else { break }
            do {
                try await upload(asset, folders: &folders)
                markUploaded(asset.localIdentifier)
            } catch {
                if error.isCancellation { break }
                Journal.shared.write(tr("Автозагрузка"), error)
                failures += 1
                problem = error.russian
                remaining -= 1
                // Эти ошибки повторятся на каждом снимке, дальше идти незачем.
                if let error = error as? CloudError, [.unauthorized, .noSpace, .maintenance, .forbidden].contains(error) { break }
                if error is URLError { break }
                continue
            }
            remaining -= 1
        }
        if failures == 0, !Task.isCancelled { state.lastFinished = .now }
        save()
    }

    private func upload(_ asset: PHAsset, folders: inout Set<String>) async throws {
        let folder = try await prepareFolder(for: asset, &folders)
        for (resource, name) in files(of: asset) {
            currentName = name
            progress = 0
            let temporary = try await export(resource)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try Task.checkCancellation()
            try await client.uploadKeepingBoth(temporary, name: name, to: folder, modified: asset.creationDate, skipIdentical: true) { [weak self] value in
                Task { @MainActor in self?.progress = value }
            }
        }
    }

    private func prepareFolder(for asset: PHAsset, _ known: inout Set<String>) async throws -> String {
        let folder = options.destination(asset.creationDate ?? .now)
        if !known.contains(folder) {
            try await client.ensureFolder(folder)
            known.insert(folder)
        }
        return folder
    }

    private func files(of asset: PHAsset) -> [(PHAssetResource, String)] {
        let resources = PHAssetResource.assetResources(for: asset)
        let original = resources.first { $0.type == .photo || $0.type == .video }?.originalFilename ?? "IMG.jpg"
        let base = options.baseName(original: (original as NSString).deletingPathExtension, date: asset.creationDate ?? .now)
        return resources.compactMap { resource in
            let ext = convertsToJPEG(resource) ? "jpg" : (resource.originalFilename as NSString).pathExtension
            let name: String
            switch resource.type {
            case .pairedVideo where !options.livePhotos: return nil
            case .photo, .video, .alternatePhoto, .pairedVideo: name = "\(base).\(ext)"
            // Снимок правили на телефоне: рядом с оригиналом кладём и готовый вид.
            case .fullSizePhoto, .fullSizeVideo: name = tr("\(base) (изменено).\(ext)")
            default: return nil
            }
            return (resource, RemotePath.isSafeName(name) ? name : "\(asset.localIdentifier.sha256.prefix(12)).\(ext)")
        }
    }

    private func convertsToJPEG(_ resource: PHAssetResource) -> Bool {
        options.convertsToJPEG && (resource.type == .photo || resource.type == .fullSizePhoto) && PhotoOptions.isHEIC(resource.originalFilename)
    }

    private func export(_ resource: PHAssetResource) async throws -> URL {
        let url = BackgroundUploads.folder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: BackgroundUploads.folder, withIntermediateDirectories: true)
        let options = PHAssetResourceRequestOptions()
        // Оригинал может лежать только в iCloud.
        options.isNetworkAccessAllowed = true
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
            if convertsToJPEG(resource) { try await Task.detached { try PhotoOptions.convertToJPEG(url) }.value }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return url
    }

    private func save() { try? JSONEncoder().encode(state).write(to: file, options: .atomic) }
}

extension PhotoUploader: PHPhotoLibraryChangeObserver {
    nonisolated func photoLibraryDidChange(_ change: PHChange) {
        Task { @MainActor in self.start() }
    }
}
