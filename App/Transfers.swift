import AVFoundation
import CloudCore
import CoreTransferable
import ImageIO
import PhotosUI
import QuickLook
import SwiftUI

/// Файлы, которые человек добавил сам: идут по одному, ход виден внизу экрана.
@MainActor @Observable
final class UploadQueue {
    struct Item: Identifiable {
        let id = UUID()
        let name: String
        let folder: String
        /// Готовит файл перед отправкой; `cleanUp` вызывается в любом случае.
        let prepare: () async throws -> (url: URL, name: String, cleanUp: () -> Void)
    }

    private(set) var waiting: [Item] = []
    private(set) var current: Item?
    private(set) var progress = 0.0
    @ObservationIgnored var finished: () -> Void = {}
    @ObservationIgnored var failed: (Error) -> Void = { _ in }
    @ObservationIgnored private var task: Task<Void, Never>?
    private let client: CloudClient

    init(client: CloudClient) { self.client = client }

    var isRunning: Bool { task != nil }
    var remaining: Int { waiting.count + (current == nil ? 0 : 1) }

    func add(files: [URL], to folder: String) {
        add(files.map { url in
            Item(name: url.lastPathComponent, folder: folder) {
                let access = url.startAccessingSecurityScopedResource()
                return (url, url.lastPathComponent, { if access { url.stopAccessingSecurityScopedResource() } })
            }
        })
    }

    func add(photos: [PhotosPickerItem], to folder: String) {
        add(photos.map { photo in
            Item(name: "Фото", folder: folder) {
                guard let media = try await photo.loadTransferable(type: PickedMedia.self) else { throw CocoaError(.fileReadUnknown) }
                return (media.url, media.url.lastPathComponent, { try? FileManager.default.removeItem(at: media.url.deletingLastPathComponent()) })
            }
        })
    }

    private func add(_ items: [Item]) {
        waiting += items
        guard task == nil, !waiting.isEmpty else { return }
        task = Task {
            var lastError: Error?
            while !waiting.isEmpty, !Task.isCancelled {
                let item = waiting.removeFirst()
                current = item
                progress = 0
                do {
                    let file = try await item.prepare()
                    defer { file.cleanUp() }
                    let modified = try? file.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    try await client.uploadKeepingBoth(file.url, name: file.name, to: item.folder, modified: modified) { [weak self] value in
                        Task { @MainActor in self?.progress = value }
                    }
                    finished()
                } catch { lastError = error }
            }
            current = nil
            task = nil
            if let lastError { failed(lastError) }
        }
    }

    func stop() {
        waiting = []
        task?.cancel()
    }

    func wait() async { await task?.value }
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
    @ObservationIgnored private var task: Task<Void, Never>?
    private let client: CloudClient

    init(client: CloudClient) { self.client = client }

    func open(_ item: RemoteItem) {
        load(item) { [weak self] url in
            if QLPreviewController.canPreview(url as NSURL) { self?.preview = url } else { self?.share = SharedURL(url: url) }
        }
    }

    func send(_ item: RemoteItem) { load(item) { [weak self] in self?.share = SharedURL(url: $0) } }

    private func load(_ item: RemoteItem, then finish: @escaping (URL) -> Void) {
        guard task == nil else { return }
        let url = Cache.url("files", item.id + item.etag).appending(path: item.name)
        if FileManager.default.fileExists(atPath: url.path) { return finish(url) }
        progress = 0
        task = Task {
            defer { task = nil; loadingName = nil }
            // Маленький файл приходит быстрее, чем успело бы мелькнуть окно.
            let banner = Task {
                try await Task.sleep(for: .milliseconds(300))
                loadingName = item.name
            }
            defer { banner.cancel() }
            do {
                try await client.download(item.path, to: url) { [weak self] value in Task { @MainActor in self?.progress = value } }
                finish(url)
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
        let key = client.account.id + item.id + item.etag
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
            if data.flatMap(UIImage.init(data:)) == nil { data = await Self.make(item, client) }
            if let data { Cache.write(data, to: url) }
        }
        guard let data, let image = await UIImage(data: data)?.byPreparingForDisplay() else { return nil }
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
            guard let frame = try? await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image else { return nil }
            return UIImage(cgImage: frame).jpegData(compressionQuality: 0.8)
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
