import CloudCore
import Photos
import SwiftUI

/// Сам отправляет новые фото и видео с iPhone на сервер, в папку «Фото с iPhone/год/месяц».
@MainActor @Observable
final class PhotoUploader: NSObject {
    static let remoteFolder = "Фото с iPhone"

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
    }

    private var state: State { didSet { if state.enabled != oldValue.enabled || state.includesVideos != oldValue.includesVideos { save() } } }
    private(set) var remaining = 0
    private(set) var progress = 0.0
    private(set) var currentName: String?
    private(set) var problem: String?
    private(set) var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @ObservationIgnored private var task: Task<Void, Never>?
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
            state.uploaded.insert(asset)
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
                var files: [(url: URL, name: String)] = []
                for (resource, name) in Self.files(of: asset) { files.append((try await export(resource), name)) }
                guard !Task.isCancelled, !files.isEmpty else { return files.forEach { try? FileManager.default.removeItem(at: $0.url) } }
                state.handedOver = (state.handedOver ?? [:]).merging([asset.localIdentifier: files.count]) { $1 }
                save()
                for file in files {
                    let request = client.backgroundUploadRequest(to: "\(folder)/\(file.name)", modified: asset.creationDate)
                    BackgroundUploads.shared.send(request, file: file.url, asset: asset.localIdentifier, wifiOnly: AppSettings.shared.wifiOnly)
                }
            } catch { return }
        }
    }

    var isEnabled: Bool { state.enabled }
    var isRunning: Bool { task != nil }
    var uploadedCount: Int { state.uploaded.count }
    var hasSkipped: Bool { !state.skipped.isEmpty }
    var lastFinished: Date? { state.lastFinished }
    var includesVideos: Bool {
        get { state.includesVideos }
        set { state.includesVideos = newValue; if newValue { start() } }
    }

    /// - Parameter everything: отправить и то, что уже есть на телефоне.
    func enable(everything: Bool) async {
        authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else {
            problem = "Нет доступа к фото. Его можно дать в настройках iPhone."
            return
        }
        problem = nil
        state.skipped = everything ? [] : Set(allAssets().map(\.localIdentifier)).subtracting(state.uploaded)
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
            problem = "Нет доступа к фото. Его можно дать в настройках iPhone."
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
        let found = PHAsset.fetchAssets(with: options)
        return found.objects(at: IndexSet(integersIn: 0..<found.count))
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
        problem = nil
        guard !pending.isEmpty else {
            state.lastFinished = .now
            return save()
        }
        guard manually ? true : await NetworkState.shared.allowsAutomaticTransfer(wifiOnly: AppSettings.shared.wifiOnly) else {
            problem = AppSettings.shared.wifiOnly ? "Жду Wi‑Fi" : "Жду интернет"
            return
        }

        var folders = Set<String>()
        var failures = 0
        for asset in pending {
            guard !Task.isCancelled, state.enabled else { break }
            do {
                try await upload(asset, folders: &folders)
                state.uploaded.insert(asset.localIdentifier)
                save()
            } catch {
                if error.isCancellation { break }
                failures += 1
                problem = error.russian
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
        for (resource, name) in Self.files(of: asset) {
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
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: asset.creationDate ?? .now)
        let folder = "\(Self.remoteFolder)/\(String(format: "%04d/%02d", parts.year ?? 1970, parts.month ?? 1))"
        if !known.contains(folder) {
            try await client.ensureFolder(folder)
            known.insert(folder)
        }
        return folder
    }

    private static func files(of asset: PHAsset) -> [(PHAssetResource, String)] {
        let resources = PHAssetResource.assetResources(for: asset)
        let original = resources.first { $0.type == .photo || $0.type == .video }?.originalFilename ?? "IMG.jpg"
        let base = (original as NSString).deletingPathExtension
        return resources.compactMap { resource in
            let ext = (resource.originalFilename as NSString).pathExtension
            let name: String
            switch resource.type {
            case .photo, .video, .alternatePhoto, .pairedVideo: name = "\(base).\(ext)"
            // Снимок правили на телефоне: рядом с оригиналом кладём и готовый вид.
            case .fullSizePhoto, .fullSizeVideo: name = "\(base) (изменено).\(ext)"
            default: return nil
            }
            return (resource, RemotePath.isSafeName(name) ? name : "\(asset.localIdentifier.sha256.prefix(12)).\(ext)")
        }
    }

    private func export(_ resource: PHAssetResource) async throws -> URL {
        let url = BackgroundUploads.folder.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: BackgroundUploads.folder, withIntermediateDirectories: true)
        let options = PHAssetResourceRequestOptions()
        // Оригинал может лежать только в iCloud.
        options.isNetworkAccessAllowed = true
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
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
