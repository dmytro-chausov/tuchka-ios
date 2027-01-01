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
    private let folder: URL
    private let list: URL

    init(client: CloudClient, folder: URL) {
        self.client = client
        self.folder = folder.appending(path: "offline")
        list = folder.appending(path: "offline.json")
        items = (try? JSONDecoder().decode([RemoteItem].self, from: Data(contentsOf: list))) ?? []
    }

    func contains(_ item: RemoteItem) -> Bool { items.contains { $0.id == item.id } }

    private func place(_ item: RemoteItem) -> URL { folder.appending(path: item.id.sha256) }

    /// Скачанная копия; `anyVersion` — подойдёт и устаревшая, когда нет связи.
    func file(for item: RemoteItem, anyVersion: Bool = false) -> URL? {
        guard let saved = items.first(where: { $0.id == item.id }), anyVersion || saved.etag == item.etag else { return nil }
        let url = place(saved).appending(path: saved.name)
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
        try? FileManager.default.removeItem(at: place(item))
        save()
    }

    func toggle(_ item: RemoteItem) { if contains(item) { remove(item) } else { add([item]) } }

    /// Скачивает недостающее и обновлённое.
    func refresh(automatic: Bool = false) {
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
                        try? FileManager.default.removeItem(at: place(saved))
                        try FileManager.default.createDirectory(at: place(saved), withIntermediateDirectories: true)
                        try FileManager.default.moveItem(at: temporary, to: place(saved).appending(path: fresh.name))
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
            let folder = place(items[index])
            let name = items[index].name
            items[index].path = new
            if items[index].name != name {
                try? FileManager.default.moveItem(at: folder.appending(path: name), to: folder.appending(path: items[index].name))
            }
        }
        save()
    }

    func stop() { task?.cancel() }
    func wait() async { await task?.value }

    private func save() { try? JSONEncoder().encode(items).write(to: list, options: .atomic) }
}

struct OfflineView: View {
    @Environment(Session.self) private var session
    @Environment(OfflineStore.self) private var offline
    let push: (FilesRoute) -> Void

    var body: some View {
        let items = session.hidden.visible(offline.items).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        List {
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
