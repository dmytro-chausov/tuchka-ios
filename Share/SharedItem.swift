import CloudCore
import Foundation
import UIKit
import UniformTypeIdentifiers

/// Достаёт из «Поделиться» сам файл.
/// Многие программы первым предлагают `public.file-url`, то есть адрес файла. Для системы это тоже данные,
/// и если взять их как есть, на сервер уедет текст «file:///…» вместо содержимого.
enum SharedItem {
    /// Ссылка рядом с файлом (адрес страницы, с которой он взят) на сервере не нужна.
    static func worthSending(_ items: [NSItemProvider]) -> [NSItemProvider] {
        let files = items.filter { !contentTypes($0).isEmpty || $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        return files.isEmpty ? items : files
    }

    private static func contentTypes(_ item: NSItemProvider) -> [UTType] {
        item.registeredTypeIdentifiers.compactMap { UTType($0) }.filter { $0.conforms(to: .data) && !$0.conforms(to: .url) }
    }

    static func copy(_ item: NSItemProvider) async throws -> URL {
        var failure: Error?
        // Адрес файла надёжнее всего: по нему лежит оригинал с настоящим именем.
        if item.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            do { if let file = try await load(item, .fileURL) { return file } } catch { failure = error }
        }
        for type in contentTypes(item) {
            do { return try await represent(item, type) } catch { failure = failure ?? error }
            do { if let file = try await load(item, type) { return file } } catch { failure = failure ?? error }
        }
        throw failure ?? NoFile()
    }

    /// Программа дала только ссылку на страницу.
    struct NoFile: LocalizedError { var errorDescription: String? { tr("Программа отдала только ссылку, а не сам файл. Сохраните файл на iPhone и поделитесь им оттуда.") } }

    /// Система удаляет свой файл сразу после ответа, поэтому копируем его внутри.
    private static func represent(_ item: NSItemProvider, _ type: UTType) async throws -> URL {
        try await withCheckedThrowingContinuation { answer in
            _ = item.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                answer.resume(with: Result {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    return try keep(url, type)
                })
            }
        }
    }

    /// Программа может отдать адрес, данные или картинку в памяти.
    private static func load(_ item: NSItemProvider, _ type: UTType) async throws -> URL? {
        let suggested = item.suggestedName
        return try await withCheckedThrowingContinuation { answer in
            item.loadItem(forTypeIdentifier: type.identifier, options: nil) { value, error in
                answer.resume(with: Result {
                    if let error { throw error }
                    if type.conforms(to: .url) {
                        let url = (value as? URL) ?? (value as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                        guard let url, url.isFileURL else { return nil }
                        return try keep(url, nil)
                    }
                    if let url = value as? URL { return url.isFileURL ? try keep(url, type) : nil }
                    if let data = value as? Data { return try write(data, suggested, type) }
                    if let data = (value as? UIImage)?.pngData() { return try write(data, suggested, .png) }
                    return nil
                })
            }
        }
    }

    private static func keep(_ url: URL, _ type: UTType?) throws -> URL {
        let allowed = url.startAccessingSecurityScopedResource()
        defer { if allowed { url.stopAccessingSecurityScopedResource() } }
        let place = try makePlace(url.lastPathComponent, type)
        var copied: Result<Void, Error>?
        var refused: NSError?
        // Через координатор: файл из iCloud сначала скачивается.
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &refused) { real in
            copied = Result {
                if try real.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { throw CocoaError(.fileReadUnknown) }
                try FileManager.default.copyItem(at: real, to: place)
            }
        }
        if let refused { throw refused }
        try copied?.get()
        return place
    }

    private static func write(_ data: Data, _ name: String?, _ type: UTType) throws -> URL {
        var name = name ?? ""
        if !name.isEmpty, (name as NSString).pathExtension.isEmpty, let ending = type.preferredFilenameExtension { name += "." + ending }
        let place = try makePlace(name, type)
        try data.write(to: place)
        return place
    }

    private static func makePlace(_ name: String, _ type: UTType?) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: RemotePath.isSafeName(name) ? name : tr("Файл.") + (type?.preferredFilenameExtension ?? "bin"))
    }
}
