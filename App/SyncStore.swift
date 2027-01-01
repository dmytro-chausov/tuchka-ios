import CloudCore
import SwiftUI

struct SyncPair: Codable, Identifiable, Hashable {
    var id = UUID()
    /// Папка на сервере.
    var remote: String
    /// Папка в «Файлы → На iPhone → Nextcloud Sync».
    var local: String
    var lastFinished: Date?

    var url: URL { URL.documentsDirectory.appending(path: local) }
}

/// Папки, которые одинаковы на телефоне и на сервере.
@MainActor @Observable
final class SyncStore {
    enum Status: Equatable {
        case idle
        case waiting(String)
        case running(SyncProgress?)
        case failed(String)
        case partly(failures: Int, first: String)
        case confirmDeletion(local: Int, remote: Int)
        case localMissing
        case remoteMissing
    }

    private(set) var pairs: [SyncPair]
    private(set) var status: [UUID: Status] = [:]
    private(set) var conflicts: [UUID: [String]] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var lastThorough: [UUID: Date] = [:]
    private let client: CloudClient
    private let folder: URL

    init(client: CloudClient, folder: URL) {
        self.client = client
        self.folder = folder
        pairs = (try? JSONDecoder().decode([SyncPair].self, from: Data(contentsOf: folder.appending(path: "pairs.json")))) ?? []
    }

    var isRunning: Bool { !tasks.isEmpty }

    /// Почему эту папку нельзя добавить; nil — можно.
    func obstacle(for remote: String) -> String? {
        if remote.isEmpty { return tr("Выберите папку внутри: всё хранилище сразу может не поместиться на телефон.") }
        if pairs.contains(where: { $0.remote == remote }) { return tr("Эта папка уже синхронизируется.") }
        if pairs.contains(where: { RemotePath.isInside(remote, $0.remote) || RemotePath.isInside($0.remote, remote) }) {
            return tr("Одна папка синхронизации не может лежать внутри другой.")
        }
        return nil
    }

    func add(remote: String) {
        guard obstacle(for: remote) == nil else { return }
        let name = RemotePath.name(remote)
        var local = name, number = 2
        while FileManager.default.fileExists(atPath: URL.documentsDirectory.appending(path: local).path) || pairs.contains(where: { $0.local == local }) {
            local = "\(name) \(number)"
            number += 1
        }
        let pair = SyncPair(remote: remote, local: local)
        pairs.append(pair)
        save()
        run(pair)
    }

    func remove(_ pair: SyncPair, deletingLocalFiles: Bool) {
        let running = tasks[pair.id]
        running?.cancel()
        pairs.removeAll { $0.id == pair.id }
        status[pair.id] = nil
        conflicts[pair.id] = nil
        save()
        let state = stateFile(pair)
        Task {
            // Пока прежний проход не остановился, он ещё может писать в эту папку.
            await running?.value
            try? FileManager.default.removeItem(at: state)
            if deletingLocalFiles { try? FileManager.default.removeItem(at: pair.url) }
        }
    }

    func startAutomatic() {
        runAllAutomatically()
        guard timer == nil else { return }
        timer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                if !Task.isCancelled, UIApplication.shared.applicationState == .active { runAllAutomatically() }
            }
        }
    }

    private func runAllAutomatically() {
        for pair in pairs {
            // Ждёт ответа человека: сам проход ничего не изменит.
            if case .confirmDeletion = status[pair.id] { continue }
            run(pair, automatic: true)
        }
    }

    func runAll() { pairs.forEach { run($0) } }

    func run(_ pair: SyncPair, automatic: Bool = false, allowMassDeletion: Bool = false) {
        guard tasks[pair.id] == nil else { return }
        // Раз в сутки проверяем все папки сервера подряд, не полагаясь на его отметки об изменениях.
        let thorough = !automatic || lastThorough[pair.id].map { $0.timeIntervalSinceNow < -86400 } ?? true
        tasks[pair.id] = Task {
            defer { tasks[pair.id] = nil }
            if automatic, !(await NetworkState.shared.allowsAutomaticTransfer(wifiOnly: AppSettings.shared.wifiOnly)) {
                status[pair.id] = .waiting(AppSettings.shared.wifiOnly ? tr("Жду Wi‑Fi") : tr("Жду интернет"))
                return
            }
            status[pair.id] = .running(nil)
            let engine = SyncEngine(client: client, remoteRoot: pair.remote, localRoot: pair.url, stateFile: stateFile(pair))
            do {
                let report = try await engine.run(thorough: thorough, allowMassDeletion: allowMassDeletion) { [weak self] value in
                    Task { @MainActor in
                        guard let self, case .running = self.status[pair.id] else { return }
                        self.status[pair.id] = .running(value)
                    }
                }
                if thorough { lastThorough[pair.id] = .now }
                if !report.conflicts.isEmpty { conflicts[pair.id, default: []] += report.conflicts }
                if let first = report.failures.first {
                    status[pair.id] = .partly(failures: report.failures.count, first: first.path)
                } else {
                    status[pair.id] = .idle
                    if let index = pairs.firstIndex(where: { $0.id == pair.id }) { pairs[index].lastFinished = .now }
                    save()
                }
            } catch SyncError.tooManyDeletions(let local, let remote) {
                status[pair.id] = .confirmDeletion(local: local, remote: remote)
            } catch SyncError.localFolderMissing {
                status[pair.id] = .localMissing
            } catch SyncError.remoteFolderMissing {
                status[pair.id] = .remoteMissing
            } catch {
                guard pairs.contains(where: { $0.id == pair.id }) else { return }
                Journal.shared.write(tr("Синхронизация"), error)
                status[pair.id] = error.isCancellation ? .idle : .failed(error.russian)
            }
        }
    }

    /// Без записанного состояния движок ничего не удаляет: недостающее скачивается, лишнее отправляется на сервер.
    func restore(_ pair: SyncPair) {
        guard tasks[pair.id] == nil else { return }
        try? FileManager.default.removeItem(at: stateFile(pair))
        run(pair)
    }

    func dismissConflicts(_ pair: SyncPair) { conflicts[pair.id] = nil }

    func stop() {
        timer?.cancel()
        timer = nil
        tasks.values.forEach { $0.cancel() }
    }

    func wait() async { for task in tasks.values { await task.value } }

    private func stateFile(_ pair: SyncPair) -> URL { folder.appending(path: "sync-\(pair.id.uuidString).json") }
    private func save() { try? JSONEncoder().encode(pairs).write(to: folder.appending(path: "pairs.json"), options: .atomic) }
}
