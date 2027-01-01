import CloudCore
import SwiftUI

/// Файлы, которые всегда лежат на iPhone и открываются без интернета. Новая версия с сервера скачивается сама.
@MainActor @Observable
final class OfflineStore {
    private(set) var items: [RemoteItem] = []
    private(set) var isRunning = false
    private(set) var current: String?
    private(set) var progress = 0.0
    private(set) var total = 0
    private(set) var passed = 0
    /// Чего не удалось скачать в последний раз.
    private(set) var problems: [String: String] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    private let client: CloudClient
    private let privateFolder: URL
    private let list: URL
    private let copyList: URL
    /// Путь лежит в скрытой папке: такие файлы в «Файлы» не кладём.
    @ObservationIgnored var isHidden: (String) -> Bool = { _ in false }
    private var copies: [String: Copy] = [:]

    private struct Copy: Codable {
        var name: String
        var isVisible: Bool
        /// Каким файл был сразу после скачивания.
        var modified: Date
        var size: Int64
    }

    init(client: CloudClient, folder: URL) {
        self.client = client
        privateFolder = folder.appending(path: "offline")
        copyList = folder.appending(path: "offline-copies.json")
        list = folder.appending(path: "offline.json")
        items = (try? JSONDecoder().decode([RemoteItem].self, from: Data(contentsOf: list))) ?? []
        copies = (try? JSONDecoder().decode([String: Copy].self, from: Data(contentsOf: copyList))) ?? [:]
    }

    func contains(_ item: RemoteItem) -> Bool { items.contains { $0.id == item.id } }

    // MARK: Где лежат копии

    /// Папка в «Файлах» iPhone: «На iPhone», «Nextcloud». Название выбираем один раз, при смене языка оно остаётся.
    static var folder: URL {
        let key = "offlineFolder", documents = URL.documentsDirectory
        if let name = UserDefaults.standard.string(forKey: key) { return documents.appending(path: name) }
        let name = free(tr("Без интернета"), in: documents)
        UserDefaults.standard.set(name, forKey: key)
        return documents.appending(path: name)
    }

    private static func free(_ name: String, in folder: URL) -> String {
        var result = name, number = 2
        while FileManager.default.fileExists(atPath: folder.appending(path: result).path) {
            result = RemotePath.adding(suffix: String(number), to: name)
            number += 1
        }
        return result
    }

    private func privatePlace(_ id: String) -> URL { privateFolder.appending(path: id.sha256) }

    private func url(_ id: String) -> URL? {
        copies[id].map { ($0.isVisible ? Self.folder : privatePlace(id)).appending(path: $0.name) }
    }

    private static func stamp(_ url: URL) -> (modified: Date, size: Int64)? {
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path), let modified = values[.modificationDate] as? Date,
              let size = values[.size] as? NSNumber else { return nil }
        return (modified, size.int64Value)
    }

    /// Человек изменил копию в другой программе: такую не затираем и не удаляем.
    private func isEdited(_ id: String) -> Bool {
        guard let copy = copies[id], copy.isVisible, let url = url(id), let now = Self.stamp(url) else { return false }
        return now.size != copy.size || abs(now.modified.timeIntervalSince(copy.modified)) > 1
    }

    /// Кладёт готовый файл на место копии. Файлы из скрытых папок остаются внутри приложения.
    private func put(_ file: URL, _ item: RemoteItem) throws {
        let isVisible = !isHidden(item.path)
        let folder = isVisible ? Self.folder : privatePlace(item.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = Self.free(item.name, in: folder)
        let place = folder.appending(path: name)
        try FileManager.default.moveItem(at: file, to: place)
        guard let stamp = Self.stamp(place) else { throw CocoaError(.fileNoSuchFile) }
        copies[item.id] = Copy(name: name, isVisible: isVisible, modified: stamp.modified, size: stamp.size)
    }

    private func dropCopy(_ item: RemoteItem) {
        if let url = url(item.id) {
            if isEdited(item.id) {
                let aside = Self.free(RemotePath.adding(suffix: tr("изменено на iPhone"), to: url.lastPathComponent), in: url.deletingLastPathComponent())
                try? FileManager.default.moveItem(at: url, to: url.deletingLastPathComponent().appending(path: aside))
            } else { try? FileManager.default.removeItem(at: url) }
        }
        copies[item.id] = nil
        try? FileManager.default.removeItem(at: privatePlace(item.id))
    }

    /// Раскладывает копии по местам: прежние переносит в видимую папку, из скрытых папок убирает с глаз.
    func arrange() {
        for item in items {
            let old = privatePlace(item.id).appending(path: item.name)
            if copies[item.id] == nil, let stamp = Self.stamp(old) {
                copies[item.id] = Copy(name: item.name, isVisible: false, modified: stamp.modified, size: stamp.size)
            }
            guard let copy = copies[item.id], copy.isVisible == isHidden(item.path), let url = url(item.id), FileManager.default.fileExists(atPath: url.path) else { continue }
            do { try put(url, item) } catch { Journal.shared.write(tr("Без интернета"), error) }
        }
        save()
    }

    /// Файл удалили или переименовали в «Файлах»: значит, хранить его больше не просят.
    private func noticeDeleted() {
        for item in items where copies[item.id]?.isVisible == true {
            if let url = url(item.id), !FileManager.default.fileExists(atPath: url.path) { remove(item) }
        }
    }

    /// Скачанная копия; `anyVersion` — подойдёт и устаревшая, когда нет связи.
    func file(for item: RemoteItem, anyVersion: Bool = false) -> URL? {
        guard let saved = items.first(where: { $0.id == item.id }), anyVersion || saved.etag == item.etag, let url = url(saved.id) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func add(_ new: [RemoteItem]) {
        let fresh = new.filter { !$0.isFolder && !contains($0) }
        items += fresh
        total += fresh.count
        save()
        refresh()
    }

    func remove(_ item: RemoteItem) {
        items.removeAll { $0.id == item.id }
        problems[item.id] = nil
        dropCopy(item)
        save()
    }

    func toggle(_ item: RemoteItem) { if contains(item) { remove(item) } else { add([item]) } }

    /// Скачивает недостающее и обновлённое.
    func refresh(automatic: Bool = false) {
        noticeDeleted()
        guard task == nil, !items.isEmpty else { return }
        isRunning = true
        passed = 0
        total = items.count { file(for: $0) == nil }
        task = Task {
            defer { task = nil; isRunning = false; current = nil; total = 0 }
            if automatic, await !NetworkState.shared.allowsAutomaticTransfer(wifiOnly: AppSettings.shared.wifiOnly) { return }
            var done = Set<String>()
            // Пока идёт скачивание, в список могли добавить ещё.
            while !Task.isCancelled, let saved = items.first(where: { !done.contains($0.id) }) {
                done.insert(saved.id)
                let expected = file(for: saved) == nil
                defer { if expected { passed += 1 } }
                do {
                    let fresh = try await client.item(at: saved.path)
                    guard fresh.id == saved.id else { throw CloudError.notFound }
                    if file(for: fresh) == nil {
                        let temporary = URL.temporaryDirectory.appending(path: UUID().uuidString)
                        defer { try? FileManager.default.removeItem(at: temporary) }
                        // На сервере появилась новая версия: в счёт она ещё не вошла.
                        if !expected { total += 1 }
                        defer { if !expected { passed += 1 } }
                        current = fresh.name
                        progress = 0
                        try await client.download(fresh.path, to: temporary) { [weak self] value in Task { @MainActor in self?.progress = value } }
                        // Пока качали, человек мог убрать файл из списка.
                        guard contains(saved) else { continue }
                        dropCopy(saved)
                        try? FileManager.default.setAttributes([.modificationDate: fresh.modified], ofItemAtPath: temporary.path)
                        try put(temporary, fresh)
                    }
                    if let index = items.firstIndex(where: { $0.id == saved.id }) { items[index] = fresh }
                    problems[saved.id] = nil
                } catch {
                    if error.isCancellation { return }
                    problems[saved.id] = error.russian
                    Journal.shared.write(tr("Без интернета"), error)
                    if error is URLError { break }
                }
            }
            save()
        }
    }

    /// Файл перенесли или переименовали в приложении.
    func moved(_ item: RemoteItem, to path: String) {
        for index in items.indices {
            let old = items[index].path
            let new = old == item.path ? path : RemotePath.isInside(old, item.path) ? path + old.dropFirst(item.path.count) : old
            guard new != old else { continue }
            let name = items[index].name
            items[index].path = new
            if items[index].name != name, let url = url(items[index].id) { try? put(url, items[index]) }
        }
        arrange()
    }

    func stop() { task?.cancel() }
    func wait() async { await task?.value }

    private func save() {
        try? JSONEncoder().encode(items).write(to: list, options: .atomic)
        try? JSONEncoder().encode(copies).write(to: copyList, options: .atomic)
    }
}

struct OfflineView: View {
    @Environment(Session.self) private var session
    @Environment(OfflineStore.self) private var offline
    let push: (FilesRoute) -> Void

    var body: some View {
        let items = session.hidden.visible(offline.items).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        List {
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(tr("Эти файлы лежат в приложении «Файлы»: «На iPhone», затем «Nextcloud», папка «\(OfflineStore.folder.lastPathComponent)». Правки оттуда на сервер не уходят, для этого есть вкладка «Папки»."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(tr("Открыть в «Файлах»"), systemImage: "folder") { PhoneFiles.open(OfflineStore.folder) }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).font(.subheadline.weight(.semibold))
                }
                .listRowSeparator(.hidden)
                .padding(.vertical, 4)
            }
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 4) {
                    ItemRow(item: item, push: push, showsPlace: true)
                    if let problem = offline.problems[item.id] { Text(problem).font(.caption).foregroundStyle(.red) }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if items.isEmpty {
                ContentUnavailableView(tr("Пока пусто"), systemImage: "arrow.down.circle",
                                       description: Text(tr("В меню файла выберите «Хранить на iPhone», и он откроется даже без интернета.")))
            }
        }
        .refreshable { offline.refresh(); await offline.wait() }
        .navigationTitle(tr("Без интернета"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
