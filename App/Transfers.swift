import AVFoundation
import CloudArchive
import CloudCore
import CoreTransferable
import ImageIO
import PhotosUI
import QuickLook
import SwiftUI

/// Файлы, которые человек добавил сам: идут по одному. Ход виден на всех вкладках, неотправленное остаётся в списке.
@MainActor @Observable
final class UploadQueue {
    enum State: Equatable {
        case waiting, sending, done
        /// `byConnection` — виновата связь, при возвращении в приложение попробуем ещё раз сами.
        case failed(String, byConnection: Bool)
    }

    struct Item: Identifiable {
        let id = UUID()
        var name: String
        let folder: String
        var size: Int64?
        var state = State.waiting
        /// Относится к нынешней отправке, а не осталось от прошлой.
        var counts = true
        /// Готовит файл перед отправкой; `cleanUp` получает ответ, отправлен ли он.
        let prepare: () async throws -> (url: URL, name: String, cleanUp: (Bool) -> Void)

        var hasFailed: Bool { if case .failed = state { true } else { false } }
    }

    private(set) var items: [Item] = []
    private(set) var progress = 0.0
    /// Сколько файлов ушло в только что законченной отправке. Через несколько секунд снова nil.
    private(set) var justSent: Int?
    private(set) var isRunning = false
    @ObservationIgnored var finished: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var paused = false
    private let client: CloudClient

    init(client: CloudClient) { self.client = client }

    var current: Item? { items.first { $0.state == .sending } }
    var total: Int { items.count { $0.counts } }
    var passed: Int { items.count { $0.counts && ($0.state == .done || $0.hasFailed) } }
    var failures: Int { items.count(where: \.hasFailed) }

    func add(files: [URL], to folder: String) {
        add(files.map { url in
            let access = url.startAccessingSecurityScopedResource()
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            if access { url.stopAccessingSecurityScopedResource() }
            return Item(name: url.lastPathComponent, folder: folder, size: size.map(Int64.init)) {
                let access = url.startAccessingSecurityScopedResource()
                return (url, url.lastPathComponent, { _ in if access { url.stopAccessingSecurityScopedResource() } })
            }
        })
    }

    func add(photos: [PhotosPickerItem], to folder: String) {
        add(photos.enumerated().map { number, photo in
            // Настоящее имя iPhone отдаёт только вместе со снимком.
            Item(name: photos.count == 1 ? tr("Снимок") : tr("Снимок \(number + 1)"), folder: folder) {
                guard let media = try await photo.loadTransferable(type: PickedMedia.self) else { throw CocoaError(.fileReadUnknown) }
                return (media.url, media.url.lastPathComponent, { _ in try? FileManager.default.removeItem(at: media.url.deletingLastPathComponent()) })
            }
        })
    }

    /// Свежий снимок, скан или запись: свой временный файл удаляем, только когда он уже на сервере.
    func add(captured file: URL, to folder: String) {
        add([Item(name: file.lastPathComponent, folder: folder) {
            (file, file.lastPathComponent, { sent in if sent { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) } })
        }])
    }

    private func add(_ new: [Item]) {
        guard !new.isEmpty else { return }
        if !isRunning {
            items.removeAll { $0.state == .done }
            for index in items.indices { items[index].counts = false }
        }
        items += new
        paused = false
        start()
    }

    private func start() {
        guard !paused, !isRunning, items.contains(where: { $0.state == .waiting }) else { return }
        isRunning = true
        justSent = nil
        task = Task {
            while !Task.isCancelled, let next = items.first(where: { $0.state == .waiting }) { await send(next) }
            isRunning = false
            progress = 0
            let sent = items.count { $0.counts && $0.state == .done }
            // Остановили и сразу добавили новое: прежний проход его не видел.
            if Task.isCancelled { return start() }
            guard sent > 0 else { return }
            justSent = sent
            try? await Task.sleep(for: .seconds(5))
            if !isRunning { justSent = nil }
        }
    }

    private func change(_ id: UUID, _ edit: (inout Item) -> Void) {
        if let index = items.firstIndex(where: { $0.id == id }) { edit(&items[index]) }
    }

    private func send(_ item: Item) async {
        progress = 0
        change(item.id) { $0.state = .sending }
        for attempt in 0... {
            do {
                let file = try await item.prepare()
                var sent = false
                defer { file.cleanUp(sent) }
                let values = try? file.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                change(item.id) { $0.name = file.name; $0.size = values?.fileSize.map(Int64.init) }
                // При повторе файл мог уже дойти, хотя ответа мы не увидели: вторую копию не делаем.
                try await client.uploadKeepingBoth(file.url, name: file.name, to: item.folder, modified: values?.contentModificationDate, skipIdentical: attempt > 0) { [weak self] value in
                    Task { @MainActor in if self?.current?.id == item.id { self?.progress = value } }
                }
                sent = true
                change(item.id) { $0.state = .done }
                return finished()
            } catch {
                if Task.isCancelled || error.isCancellation { return change(item.id) { $0.state = .waiting } }
                let byConnection = error is URLError
                if byConnection, attempt < 2 {
                    try? await Task.sleep(for: .seconds(3))
                    if Task.isCancelled { return change(item.id) { $0.state = .waiting } }
                    continue
                }
                Journal.shared.write(tr("Отправка файла"), error)
                let state = State.failed(error.russian, byConnection: byConnection)
                change(item.id) { $0.state = state }
                // Эти ошибки повторятся на каждом файле, дальше идти незачем.
                if byConnection || (error as? CloudError).map({ [.unauthorized, .noSpace, .maintenance].contains($0) }) == true {
                    for index in items.indices where items[index].state == .waiting { items[index].state = state }
                }
                return
            }
        }
    }

    func retry() {
        paused = false
        retry { _ in true }
    }

    /// Связь могла пропасть, пока приложение было свёрнуто.
    func resume() {
        paused = false
        retry { if case .failed(_, byConnection: true) = $0.state { true } else { false } }
        start()
    }

    private func retry(_ which: (Item) -> Bool) {
        let chosen = Set(items.filter { $0.hasFailed && which($0) }.map(\.id))
        guard !chosen.isEmpty else { return }
        if !isRunning { for index in items.indices { items[index].counts = false } }
        for index in items.indices where chosen.contains(items[index].id) { items[index].state = .waiting; items[index].counts = true }
        start()
    }

    /// Убирает из списка отправленное и неудавшееся.
    func clear() {
        items.removeAll { $0.state == .done || $0.hasFailed }
        justSent = nil
    }

    func forget(_ item: Item) { if item.state != .sending { items.removeAll { $0.id == item.id } } }

    /// Человек передумал: остаток не отправляем.
    func stop() {
        items.removeAll { $0.state == .waiting || $0.state == .sending }
        task?.cancel()
    }

    /// iOS забирает время: очередь остаётся и продолжится при возвращении.
    func pause() {
        paused = true
        task?.cancel()
    }

    func wait() async { while isRunning { await task?.value } }
}

struct PickedMedia: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try PickedMedia(copying: $0.file) }
        FileRepresentation(importedContentType: .image) { try PickedMedia(copying: $0.file) }
    }

    /// Система удаляет свой файл сразу после передачи, поэтому оставляем копию.
    init(copying file: URL) throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appending(path: file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: url)
    }
}

/// Скачивает файл и открывает его. Уже скачанная версия открывается сразу и без интернета.
@MainActor @Observable
final class FileOpener {
    var preview: URL?
    var share: SharedURL?
    private(set) var loadingName: String?
    private(set) var progress = 0.0
    @ObservationIgnored var failed: (Error) -> Void = { _ in }
    @ObservationIgnored var willPlay: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?
    private let client: CloudClient
    private let offline: OfflineStore
    @ObservationIgnored let player: StreamPlayer

    init(client: CloudClient, offline: OfflineStore) {
        player = StreamPlayer(client: client)
        self.client = client
        self.offline = offline
    }

    private func show(_ url: URL) {
        if QLPreviewController.canPreview(url as NSURL) { preview = url } else { share = SharedURL(url: url) }
    }

    /// Открытое видео.
    var film: Film?
    /// Видео в окошке поверх других программ.
    @ObservationIgnored var floating: AppleEngine?

    struct Film: Identifiable {
        let item: RemoteItem
        /// Готовая копия на телефоне; nil — читаем с сервера.
        let file: URL?
        /// Уже играющее видео, которое вернулось из окошка поверх других программ.
        var playing: AppleEngine?
        var usesMPV = false
        var id: String { item.id }
    }

    /// Открытое фото и соседние, которые можно листать.
    var photo: PhotoShow?

    struct PhotoShow: Identifiable {
        let id = UUID()
        let items: [RemoteItem]
        let start: RemoteItem
    }

    /// Анимацию и рисунки из линий свой просмотр не умеет, их показывает iPhone.
    private static func isPhoto(_ item: RemoteItem) -> Bool {
        item.contentType.hasPrefix("image/") && !item.contentType.contains("gif") && !item.contentType.contains("svg")
    }

    /// Открытый архив.
    var archive: ArchiveShow?
    @ObservationIgnored var changed: () -> Void = {}

    struct ArchiveShow: Identifiable {
        let id = UUID()
        let item: RemoteItem
        let file: URL
    }

    /// Складывает файлы и папки в один ZIP рядом с ними.
    func compress(_ items: [RemoteItem], skipping hidden: Set<String>) {
        guard let first = items.first else { return }
        let name = (items.count > 1 ? tr("Архив") : first.isFolder ? first.name : (first.name as NSString).deletingPathExtension) + ".zip"
        start(named: tr("Сжимаю: ") + name) { [client] progress in
            let work = Task.detached { try await client.pack(items, named: name, to: RemotePath.parent(first.path), skipping: hidden, progress: progress) }
            _ = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            return []
        } then: { [weak self] _ in self?.changed() }
    }

    func isReady(_ item: RemoteItem) -> Bool { ready(item) != nil }

    /// Файл целиком, с сервера или с телефона.
    func original(_ item: RemoteItem, progress: ProgressHandler? = nil) async throws -> URL {
        if let url = ready(item) { return url }
        do {
            try await client.download(item.path, to: place(item), progress: progress)
            return place(item)
        } catch let error as URLError where error.code != .cancelled {
            // Связи нет, но на телефоне может лежать прежняя версия.
            guard let old = offline.file(for: item, anyVersion: true) else { throw error }
            return old
        }
    }

    func open(_ item: RemoteItem, among list: [RemoteItem] = []) {
        if Self.isPhoto(item) {
            let photos = list.filter(Self.isPhoto)
            return photo = PhotoShow(items: photos.contains { $0.id == item.id } ? photos : [item], start: item)
        }
        if Archive.isArchive(item.name) {
            return load([item]) { [weak self] in self?.archive = ArchiveShow(item: item, file: $0[0]) }
        }
        if MPVEngine.plays(item) || AppleEngine.plays(item) || player.canStream(item) { willPlay() }
        floating?.stop()
        floating = nil
        if MPVEngine.plays(item) { return film = Film(item: item, file: ready(item), usesMPV: true) }
        if AppleEngine.plays(item) {
            // Подтверждённый вручную сертификат проигрыватель Apple не примет, а MPV читает файл через нас.
            let file = ready(item)
            return film = Film(item: item, file: file, usesMPV: file == nil && client.account.trustedCertificate != nil)
        }
        if ready(item) == nil, player.canStream(item) { stream(item) } else { load([item]) { [weak self] in self?.show($0[0]) } }
    }

    private func stream(_ item: RemoteItem) {
        guard task == nil else { return }
        progress = 0
        var asset: AVURLAsset?
        task = Task {
            let banner = Task {
                try await Task.sleep(for: .milliseconds(500))
                // Сон мог кончиться вместе с работой: без проверки окно оставалось бы навсегда.
                try Task.checkCancellation()
                loadingName = item.name
            }
            // Не вышло сыграть с сервера: скачиваем и открываем как обычный файл, там же покажется и ошибка связи.
            do { asset = try await player.prepare(item) } catch { Journal.shared.write(tr("Видео с сервера"), error) }
            banner.cancel()
            loadingName = nil
            task = nil
            guard !Task.isCancelled else { return }
            if let asset { player.show(asset, item) } else { load([item]) { [weak self] in self?.show($0[0]) } }
        }
    }

    func send(_ items: [RemoteItem]) { load(items) { [weak self] in self?.share = SharedURL(urls: $0) } }

    func open(_ version: FileVersion, of item: RemoteItem) {
        let url = Cache.url("versions", item.id + "#" + version.id).appending(path: item.name)
        if FileManager.default.fileExists(atPath: url.path) { return show(url) }
        start(named: item.name) { [client] progress in
            try await client.download(version, of: item, to: url, progress: progress)
            return [url]
        } then: { [weak self] in self?.show($0[0]) }
    }

    private func place(_ item: RemoteItem) -> URL { Cache.url("files", item.id + item.etag).appending(path: item.name) }

    /// Готовая копия этой версии файла на телефоне.
    private func ready(_ item: RemoteItem) -> URL? {
        if let url = offline.file(for: item) { return url }
        let url = place(item)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func load(_ items: [RemoteItem], then finish: @escaping ([URL]) -> Void) {
        let found = items.compactMap(ready)
        if found.count == items.count { return finish(found) }
        start(named: items.count == 1 ? items[0].name : plural(items.count, tr("файл"), tr("файла"), tr("файлов"))) { [weak self] progress in
            var urls: [URL] = []
            for item in items {
                guard let self else { throw CancellationError() }
                urls.append(try await self.original(item, progress: progress))
            }
            return urls
        } then: { finish($0) }
    }

    private func start(named name: String, _ work: @escaping @MainActor (@escaping ProgressHandler) async throws -> [URL], then finish: @escaping ([URL]) -> Void) {
        guard task == nil else { return }
        progress = 0
        task = Task {
            defer { task = nil; loadingName = nil }
            // Маленький файл приходит быстрее, чем успело бы мелькнуть окно.
            let banner = Task {
                try await Task.sleep(for: .milliseconds(300))
                try Task.checkCancellation()
                loadingName = name
            }
            defer { banner.cancel() }
            do {
                finish(try await work { [weak self] value in Task { @MainActor in self?.progress = value } })
            } catch { failed(error) }
        }
    }

    func cancel() { task?.cancel() }
}

/// Миниатюры для вкладки «Фото» и списка файлов.
actor Thumbnails {
    static let shared = Thumbnails()
    private let memory = NSCache<NSString, UIImage>()
    private var running = 0
    private var queue: [CheckedContinuation<Void, Never>] = []

    init() { memory.countLimit = 400 }

    func image(for item: RemoteItem, client: CloudClient) async -> UIImage? {
        let isVideo = item.contentType.hasPrefix("video/")
        // «-2»: у видео раньше сохранялся и чёрный кадр.
        let key = client.account.id + item.id + item.etag + (isVideo ? "-2" : "")
        if let image = memory.object(forKey: key as NSString) { return image }
        let url = Cache.url("previews", key)
        var data = try? Data(contentsOf: url)
        if data == nil {
            // Больше шести запросов сразу домашний сервер обычно не тянет.
            if running >= 6 { await withCheckedContinuation { queue.append($0) } } else { running += 1 }
            defer { if queue.isEmpty { running -= 1 } else { queue.removeFirst().resume() } }
            guard !Task.isCancelled else { return nil }
            // Сервер мог пообещать миниатюру и не сделать её, а для HEIC и видео часто и не обещает.
            if item.hasPreview { data = try? await client.preview(fileID: item.fileID, size: 400) }
            let ready = data.flatMap(UIImage.init(data:))
            // Видео часто начинается с чёрного: тогда ищем кадр дальше.
            if ready == nil || (isVideo && ready!.isDark) { data = await Self.make(item, client) ?? data }
            if let data { Cache.write(data, to: url) }
        }
        guard let data, let image = await UIImage(data: data)?.byPreparingForDisplay() else { return nil }
        if isVideo, image.isDark { return nil }
        memory.setObject(image, forKey: key as NSString)
        return image
    }

    /// Делает миниатюру на телефоне: у видео берёт один кадр, фото скачивает целиком, если оно не слишком большое.
    private static func make(_ item: RemoteItem, _ client: CloudClient) async -> Data? {
        if item.contentType.hasPrefix("video/") {
            // Проигрыватель не знает о подтверждённом сертификате и такой сервер не откроет.
            guard client.account.trustedCertificate == nil, let url = client.fileRequest(item.path).url,
                  let password = client.fileRequest(item.path).value(forHTTPHeaderField: "Authorization") else { return nil }
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": password]])
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 400, height: 400)
            var times = [1.0]
            if let length = try? await asset.load(.duration).seconds, length.isFinite, length > 2 { times += [length * 0.25, length * 0.5] }
            var last: UIImage?
            for time in times {
                guard !Task.isCancelled, let frame = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image else { continue }
                last = UIImage(cgImage: frame)
                if last?.isDark == false { break }
            }
            return last?.jpegData(compressionQuality: 0.8)
        }
        guard item.contentType.hasPrefix("image/"), item.size < 15_000_000 else { return nil }
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (try? await client.download(item.path, to: file)) != nil, let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 400] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options).flatMap { UIImage(cgImage: $0).jpegData(compressionQuality: 0.8) }
    }
}

extension UIImage {
    /// Почти весь чёрный.
    var isDark: Bool {
        guard let cgImage else { return false }
        var dots = [UInt8](repeating: 0, count: 256)
        let drawn = dots.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            return true
        }
        return drawn && dots.max()! < 24
    }
}
