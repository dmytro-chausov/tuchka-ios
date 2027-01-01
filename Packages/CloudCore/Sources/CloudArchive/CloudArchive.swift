import CloudCore
import Foundation

public extension CloudClient {
    /// Распаковывает скачанный архив в новую папку внутри `folder` и возвращает её путь. Готовое на сервере не затирает.
    func unpack(_ file: URL, named name: String, password: String? = nil, to folder: String,
                progress: @escaping ProgressHandler = { _ in }) async throws -> String {
        let all = try Archive.entries(of: file, named: name, password: password)
        guard !all.isEmpty else { throw ArchiveError.empty }
        let stem = Archive.stem(name)
        // В архиве уже лежит одна папка с его именем: вторую вокруг неё не делаем.
        let strips = all.allSatisfy { $0.path == stem && $0.isFolder || $0.path.hasPrefix(stem + "/") }
        // Пароль проверяем до того, как на сервере появится папка.
        if let probe = all.filter({ $0.isEncrypted && !$0.isFolder }).min(by: { $0.size ?? 0 < $1.size ?? 0 }) {
            try await Archive.extract(file, named: name, password: password, only: [probe.path]) { _, _ in }
        }
        let root = try await createNewFolder(stem, in: folder)
        let total = Double(max(1, all.reduce(0) { $0 + ($1.size ?? 0) }))
        var made: Set<String> = [""], done = 0.0

        func ensure(_ path: String) async throws {
            guard !made.contains(path) else { return }
            try await ensure(RemotePath.parent(path))
            do { try await createFolder(RemotePath.join(root, path)) } catch CloudError.alreadyExists {}
            made.insert(path)
        }

        try await Archive.extract(file, named: name, password: password) { entry, unpacked in
            let path = strips ? String(entry.path.dropFirst(stem.count + 1)) : entry.path
            guard let unpacked else { return try await ensure(path) }
            let parent = RemotePath.parent(path), before = done, size = Double(entry.size ?? 0)
            try await ensure(parent)
            try await uploadKeepingBoth(unpacked, name: RemotePath.name(path), to: RemotePath.join(root, parent), modified: entry.modified) { progress(min(1, (before + size * $0) / total)) }
            done += size
            progress(min(1, done / total))
        }
        return root
    }

    private func createNewFolder(_ name: String, in folder: String) async throws -> String {
        for number in 1...99 {
            let path = RemotePath.join(folder, number == 1 ? name : "\(name) (\(number))")
            do {
                try await createFolder(path)
                return path
            } catch CloudError.alreadyExists {}
        }
        throw CloudError.alreadyExists
    }

    /// Собирает ZIP из файлов и папок сервера и кладёт его в `folder`. Возвращает путь архива.
    func pack(_ items: [RemoteItem], named name: String, to folder: String, skipping hidden: Set<String> = [],
              progress: @escaping ProgressHandler = { _ in }) async throws -> String {
        var files: [(item: RemoteItem, path: String)] = []
        func collect(_ item: RemoteItem, _ path: String) async throws {
            guard !hidden.contains(item.path) else { return }
            try Task.checkCancellation()
            files.append((item, path))
            if item.isFolder { for child in try await list(item.path).children { try await collect(child, RemotePath.join(path, child.name)) } }
        }
        for item in items { try await collect(item, item.name) }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = work.appendingPathComponent("archive.zip"), writer = try ZipWriter(zip)
        let total = Double(max(1, files.reduce(0) { $0 + ($1.item.isFolder ? 0 : $1.item.size) }))
        var done = 0.0
        for (item, path) in files {
            if item.isFolder { try writer.addFolder(path, modified: item.modified); continue }
            let place = work.appendingPathComponent(UUID().uuidString), before = done
            try await download(item.path, to: place) { progress((before + Double(item.size) * $0) / total / 2) }
            try writer.addFile(place, as: path, modified: item.modified)
            try? FileManager.default.removeItem(at: place)
            done += Double(item.size)
        }
        try writer.finish()
        return try await uploadKeepingBoth(zip, name: name, to: folder) { progress(0.5 + $0 / 2) }
    }
}
