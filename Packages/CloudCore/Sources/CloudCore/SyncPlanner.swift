import Foundation

/// Чистая логика двусторонней синхронизации: сравнивает три снимка (телефон, сервер, прошлый раз) и решает, что делать.
/// Правила: правка сильнее удаления; если правили с двух сторон, остаются обе версии.
public enum SyncPlanner {
    public static func plan(local: [String: LocalEntry], remote: [String: RemoteItem], base: SyncState) -> [SyncAction] {
        let paths = Set(local.keys).union(remote.keys).union(base.entries.keys).sorted()
        var aside: [String] = []
        var early: [SyncAction] = [], transfers: [SyncAction] = [], deletions: [SyncAction] = []
        var keptLocally = Set<String>(), keptRemotely = Set<String>()
        var folderQuestions: [(path: String, deleteLocal: Bool)] = []

        func keep(_ path: String, in set: inout Set<String>) {
            var parent = RemotePath.parent(path)
            while !parent.isEmpty, set.insert(parent).inserted { parent = RemotePath.parent(parent) }
        }

        for path in paths {
            if let last = aside.last, RemotePath.isInside(path, last) { continue }
            let l = local[path], r = remote[path]

            if let l, let r, l.isFolder != r.isFolder {
                early.append(.setLocalAside(path))
                aside.append(path)
                keep(path, in: &keptLocally); keep(path, in: &keptRemotely)
                continue
            }

            let isFolder = l?.isFolder ?? r?.isFolder ?? false
            // Был файл, стала папка (или наоборот): прошлое состояние ничего не говорит о новом объекте.
            let b = base.entries[path].flatMap { l == nil && r == nil || $0.isFolder == isFolder ? $0 : nil }

            if isFolder {
                switch (l != nil, r != nil, b != nil) {
                case (true, true, _):
                    if b == nil { early.append(.remember(path)) }
                case (true, false, false): early.append(.createRemoteFolder(path)); keep(path, in: &keptLocally)
                case (false, true, false): early.append(.createLocalFolder(path)); keep(path, in: &keptRemotely)
                case (true, false, true): folderQuestions.append((path, true))
                case (false, true, true): folderQuestions.append((path, false))
                default: break
                }
                continue
            }

            switch (l, r, b) {
            case (nil, nil, _):
                if base.entries[path] != nil { transfers.append(.forget(path)) }
            case (let l?, let r?, let b?):
                switch (!l.matches(b), r.etag != b.etag) {
                case (false, false): break
                case (true, false): transfers.append(.upload(path, replacing: r.etag))
                case (false, true): transfers.append(.download(path))
                case (true, true): transfers.append(.resolveConflict(path))
                }
            case (_?, _?, nil): transfers.append(.resolveConflict(path))
            case (_?, nil, nil): transfers.append(.upload(path, replacing: nil)); keep(path, in: &keptLocally)
            case (nil, _?, nil): transfers.append(.download(path)); keep(path, in: &keptRemotely)
            case (let l?, nil, let b?):
                if l.matches(b) { deletions.append(.deleteLocal(path, isFolder: false)) } else {
                    transfers.append(.upload(path, replacing: nil)); keep(path, in: &keptLocally)
                }
            case (nil, let r?, let b?):
                if r.etag == b.etag { deletions.append(.deleteRemote(path, isFolder: false, etag: r.etag)) } else {
                    transfers.append(.download(path)); keep(path, in: &keptRemotely)
                }
            }
        }

        // Папку удаляем, только если внутри не осталось ничего нового; иначе возвращаем её на другую сторону.
        for question in folderQuestions {
            if question.deleteLocal {
                if keptLocally.contains(question.path) { early.append(.createRemoteFolder(question.path)) }
                else { deletions.append(.deleteLocal(question.path, isFolder: true)) }
            } else {
                if keptRemotely.contains(question.path) { early.append(.createLocalFolder(question.path)) }
                else { deletions.append(.deleteRemote(question.path, isFolder: true, etag: remote[question.path]?.etag ?? "")) }
            }
        }

        // Папки создаём сверху вниз, удаляем снизу вверх.
        return early.sorted { $0.path < $1.path } + transfers + deletions.sorted { $0.path > $1.path }
    }

    /// Защита от «пустой папки»: если пропала большая часть файлов, это чаще сбой, чем желание пользователя.
    public static func suspiciousDeletions(_ actions: [SyncAction], base: SyncState) -> (local: Int, remote: Int)? {
        let known = base.entries.values.filter { !$0.isFolder }.count
        var local = 0, remote = 0
        for action in actions {
            if case .deleteLocal(_, false) = action { local += 1 }
            if case .deleteRemote(_, false, _) = action { remote += 1 }
        }
        let worst = max(local, remote)
        guard known > 0, worst >= 5, worst * 2 > known else { return nil }
        return (local, remote)
    }
}
