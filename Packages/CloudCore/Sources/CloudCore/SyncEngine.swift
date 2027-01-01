import Foundation

/// Синхронизирует одну папку телефона с одной папкой сервера.
public actor SyncEngine {
    private let client: CloudClient
    private let remoteRoot: String
    private let localRoot: URL
    private let stateFile: URL
    private let concurrency: Int
    private var state: SyncState
    private var report = SyncReport()
    private var needsAnotherPass = false
    private var unsaved = 0
    private var completed = 0

    /// Этим словом помечаются копии файлов, изменённых с двух сторон. Приложение ставит его на своём языке.
    nonisolated(unsafe) public static var conflictWord = "конфликт"

    public init(client: CloudClient, remoteRoot: String, localRoot: URL, stateFile: URL, concurrency: Int = 4) {
        self.client = client
        self.remoteRoot = remoteRoot
        self.localRoot = localRoot
        self.stateFile = stateFile
        self.concurrency = concurrency
        // Потерянное состояние безопасно: одинаковые файлы опознаются по содержимому, ничего не удаляется.
        state = (try? JSONDecoder().decode(SyncState.self, from: Data(contentsOf: stateFile))) ?? SyncState()
    }

    /// - Parameters:
    ///   - thorough: обойти все папки сервера, не доверяя их etag (внешние хранилища не всегда его обновляют).
    ///   - allowMassDeletion: пользователь подтвердил удаление большого числа файлов.
    public func run(thorough: Bool = false, allowMassDeletion: Bool = false,
                    progress: @escaping @Sendable (SyncProgress) -> Void = { _ in }) async throws -> SyncReport {
        report = SyncReport()
        defer { try? save() }
        if !FileManager.default.fileExists(atPath: localRoot.path) {
            guard state.entries.isEmpty else { throw SyncError.localFolderMissing }
            try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        }

        // После разбора конфликтов нужен ещё один проход, чтобы отправить отложенные копии.
        for pass in 0..<3 {
            needsAnotherPass = false
            let failuresBefore = report.failures.count
            let remote = try await scanRemote(thorough: thorough && pass == 0)
            let local = try LocalScanner.scan(localRoot)
            let actions = SyncPlanner.plan(local: local, remote: remote, base: state)
            if !allowMassDeletion, let count = SyncPlanner.suspiciousDeletions(actions, base: state) {
                throw SyncError.tooManyDeletions(local: count.local, remote: count.remote)
            }
            try await execute(actions, remote: remote, progress: progress)
            settleFolders(remote, clean: !needsAnotherPass && report.failures.count == failuresBefore)
            try save()
            if !needsAnotherPass { break }
        }
        return report
    }

    // MARK: Обход сервера

    private func remotePath(_ path: String) -> String { RemotePath.join(remoteRoot, path) }
    private func localURL(_ path: String) -> URL { localRoot.appending(path: path) }

    /// Nextcloud меняет etag папки при любом изменении внутри, поэтому неизменившиеся папки повторно не читаем.
    private func scanRemote(thorough: Bool) async throws -> [String: RemoteItem] {
        var result: [String: RemoteItem] = [:]
        let prefix = remoteRoot.isEmpty ? 0 : remoteRoot.count + 1
        var level = [""]
        while !level.isEmpty {
            var next: [String] = []
            for start in stride(from: 0, to: level.count, by: concurrency) {
                let batch = level[start..<min(start + concurrency, level.count)]
                let listings = try await withThrowingTaskGroup(of: [RemoteItem].self) { group in
                    for folder in batch {
                        group.addTask { [client, path = remotePath(folder)] in
                            do { return try await client.list(path).children } catch CloudError.notFound where folder.isEmpty {
                                throw SyncError.remoteFolderMissing
                            }
                        }
                    }
                    var all: [RemoteItem] = []
                    while let part = try await group.next() { all += part }
                    return all
                }
                for var item in listings where !LocalScanner.isIgnored(item.name) {
                    item.path = String(item.path.dropFirst(prefix))
                    result[item.path] = item
                    guard item.isFolder else { continue }
                    if !thorough, let known = state.entries[item.path], known.isFolder, !known.etag.isEmpty, known.etag == item.etag {
                        for (path, entry) in state.entries where RemotePath.isInside(path, item.path) {
                            result[path] = RemoteItem(path: path, isFolder: entry.isFolder, etag: entry.etag, size: entry.size)
                        }
                    } else {
                        next.append(item.path)
                    }
                }
            }
            level = next
        }
        return result
    }

    /// Запоминаем etag папки, только если всё внутри точно синхронизировано, иначе пропустили бы недокачанное.
    private func settleFolders(_ remote: [String: RemoteItem], clean: Bool) {
        for (path, entry) in state.entries where entry.isFolder {
            state.entries[path]?.etag = clean ? (remote[path]?.etag ?? "") : ""
        }
    }

    // MARK: Выполнение

    private func execute(_ actions: [SyncAction], remote: [String: RemoteItem],
                         progress: @escaping @Sendable (SyncProgress) -> Void) async throws {
        completed = 0
        let isTransfer: (SyncAction) -> Bool = {
            switch $0 { case .download, .upload, .resolveConflict: true; default: false }
        }
        var index = 0
        while index < actions.count {
            try Task.checkCancellation()
            // Порядок важен для папок и удалений; параллельно идут только передачи.
            guard isTransfer(actions[index]) else {
                try await perform(actions[index], remote: remote)
                advance(actions[index].path, of: actions.count, progress)
                index += 1
                continue
            }
            var end = index
            while end < actions.count, isTransfer(actions[end]) { end += 1 }
            try await withThrowingTaskGroup(of: String.self) { group in
                var next = index
                while next < min(index + concurrency, end) {
                    let action = actions[next]
                    group.addTask { try await self.perform(action, remote: remote); return action.path }
                    next += 1
                }
                while let path = try await group.next() {
                    advance(path, of: actions.count, progress)
                    if next < end {
                        let action = actions[next]
                        group.addTask { try await self.perform(action, remote: remote); return action.path }
                        next += 1
                    }
                }
            }
            index = end
        }
    }

    private func advance(_ path: String, of total: Int, _ progress: @Sendable (SyncProgress) -> Void) {
        completed += 1
        progress(SyncProgress(done: completed, total: total, current: RemotePath.name(path)))
    }

    /// Ошибка одного файла не останавливает остальные; отмена, отказ в доступе и потеря связи останавливают всё.
    private func perform(_ action: SyncAction, remote: [String: RemoteItem]) async throws {
        do {
            try await apply(action, remote: remote)
        } catch let error as CancellationError {
            throw error
        } catch CloudError.unauthorized {
            throw CloudError.unauthorized
        } catch CloudError.maintenance {
            throw CloudError.maintenance
        } catch let error as URLError where [.cancelled, .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .timedOut].contains(error.code) {
            throw error
        } catch CloudError.changedOnServer {
            needsAnotherPass = true
        } catch {
            report.failures.append(.init(path: action.path, error: String(describing: error)))
        }
        unsaved += 1
        if unsaved >= 25 { try save() }
    }

    private func apply(_ action: SyncAction, remote: [String: RemoteItem]) async throws {
        let files = FileManager.default
        switch action {
        case .remember(let path):
            state.entries[path] = .init(isFolder: true, etag: "")

        case .forget(let path):
            state.entries[path] = nil

        case .createLocalFolder(let path):
            try files.createDirectory(at: localURL(path), withIntermediateDirectories: true)
            state.entries[path] = .init(isFolder: true, etag: "")

        case .createRemoteFolder(let path):
            do { try await client.createFolder(remotePath(path)) } catch CloudError.alreadyExists {}
            state.entries[path] = .init(isFolder: true, etag: "")

        case .upload(let path, let etag):
            try await upload(path, replacing: etag)

        case .download(let path):
            let before = try LocalScanner.stat(localURL(path))
            // С момента обхода файл могли изменить: тогда решаем заново, а не затираем.
            if let before, state.entries[path].map(before.matches) != true { needsAnotherPass = true; return }
            let temporary = temporaryFile()
            defer { try? files.removeItem(at: temporary) }
            let etag = try await client.download(remotePath(path), to: temporary)
            guard try LocalScanner.stat(localURL(path)) == before else { needsAnotherPass = true; return }
            try install(temporary, at: path, etag: etag, item: remote[path])
            report.downloaded += 1

        case .resolveConflict(let path):
            let temporary = temporaryFile()
            defer { try? files.removeItem(at: temporary) }
            let before = try LocalScanner.stat(localURL(path))
            let etag = try await client.download(remotePath(path), to: temporary)
            guard let now = try LocalScanner.stat(localURL(path)), now == before else { needsAnotherPass = true; return }
            if files.contentsEqual(atPath: temporary.path, andPath: localURL(path).path) {
                state.entries[path] = .init(isFolder: false, etag: etag, size: now.size, localModified: now.modified)
                return
            }
            try setAside(path)
            try install(temporary, at: path, etag: etag, item: remote[path])
            report.downloaded += 1

        case .setLocalAside(let path):
            try setAside(path)

        case .deleteLocal(let path, let isFolder):
            let url = localURL(path)
            if isFolder {
                // Внутри могли остаться новые файлы или то, что не удалилось.
                let rest = (try? files.contentsOfDirectory(atPath: url.path)) ?? []
                guard rest.allSatisfy({ LocalScanner.isIgnored($0) }) else { needsAnotherPass = true; return }
            } else if let now = try LocalScanner.stat(url), state.entries[path].map(now.matches) != true {
                needsAnotherPass = true
                return
            }
            if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
            state.entries[path] = nil
            if !isFolder { report.deletedLocally += 1 }

        case .deleteRemote(let path, let isFolder, let etag):
            if isFolder {
                // Файлы внутри уже удалены по одному. Непустая папка значит, что на сервере появилось новое.
                do {
                    let children = try await client.list(remotePath(path)).children
                    guard children.isEmpty else { needsAnotherPass = true; return }
                    try await client.delete(remotePath(path))
                } catch CloudError.notFound {}
            } else {
                do { try await client.delete(remotePath(path), ifMatches: etag) } catch CloudError.notFound {}
                report.deletedRemotely += 1
            }
            state.entries[path] = nil
        }
    }

    private func upload(_ path: String, replacing etag: String?) async throws {
        let url = localURL(path)
        guard let before = try LocalScanner.stat(url) else { needsAnotherPass = true; return }
        let result = try await client.upload(url, to: remotePath(path), modified: Date(timeIntervalSince1970: before.modified),
                                             overwrite: etag.map { .ifMatches($0) } ?? .never)
        // Запоминаем состояние «до»: если файл дописали во время отправки, следующая синхронизация отправит его снова.
        state.entries[path] = .init(isFolder: false, etag: result.etag, size: before.size, localModified: before.modified)
        report.uploaded += 1
    }

    /// Временные файлы лежат рядом с состоянием: тот же диск, поэтому замена происходит одним действием.
    private func temporaryFile() -> URL {
        stateFile.deletingLastPathComponent().appending(path: ".tuchka-\(UUID().uuidString)")
    }

    private func install(_ file: URL, at path: String, etag: String, item: RemoteItem?) throws {
        let url = localURL(path)
        let files = FileManager.default
        if let modified = item?.modified, modified > Date(timeIntervalSince1970: 0) {
            try? files.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        }
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // rename заменяет файл одним действием: в любой момент на месте либо старая версия, либо новая.
        guard rename(file.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard let now = try LocalScanner.stat(url) else { throw CocoaError(.fileNoSuchFile) }
        state.entries[path] = .init(isFolder: false, etag: etag, size: now.size, localModified: now.modified)
    }

    private func setAside(_ path: String) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let stamp = formatter.string(from: Date())
        let parent = RemotePath.parent(path), name = RemotePath.name(path)
        var copy = RemotePath.join(parent, RemotePath.adding(suffix: "\(Self.conflictWord) \(stamp)", to: name))
        var number = 2
        while FileManager.default.fileExists(atPath: localURL(copy).path) {
            copy = RemotePath.join(parent, RemotePath.adding(suffix: "\(Self.conflictWord) \(stamp) \(number)", to: name))
            number += 1
        }
        try FileManager.default.moveItem(at: localURL(path), to: localURL(copy))
        for key in state.entries.keys where key == path || RemotePath.isInside(key, path) { state.entries[key] = nil }
        report.conflicts.append(copy)
        needsAnotherPass = true
    }

    private func save() throws {
        unsaved = 0
        try FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
    }
}
