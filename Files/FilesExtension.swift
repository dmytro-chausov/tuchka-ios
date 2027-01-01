import CloudCore
import FileProvider
import UniformTypeIdentifiers

/// Сервер внутри приложения «Файлы». Файл узнаём по его номеру на сервере, он не меняется при переносе.
final class FilesExtension: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    let cloud: Cloud?
    private let manager: NSFileProviderManager?

    required init(domain: NSFileProviderDomain) {
        cloud = Cloud()
        manager = NSFileProviderManager(for: domain)
        super.init()
    }

    func invalidate() {}

    private func run(_ work: @escaping @Sendable (Cloud) async throws -> Void, failed: @escaping @Sendable (Error) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let cloud = cloud
        let task = Task {
            do {
                guard let cloud else { throw NSFileProviderError(.notAuthenticated) }
                try await work(cloud)
                progress.completedUnitCount = 100
            } catch { failed(Cloud.translate(error)) }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        run({ completionHandler(try await $0.entry(identifier), nil) }, failed: { completionHandler(nil, $0) })
    }

    func fetchContents(for identifier: NSFileProviderItemIdentifier, version: NSFileProviderItemVersion?, request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let manager = manager
        return run({ cloud in
            let entry = try await cloud.entry(identifier)
            let folder = try manager?.temporaryDirectoryURL() ?? FileManager.default.temporaryDirectory
            let file = folder.appending(path: UUID().uuidString)
            _ = try await cloud.client.download(entry.item.path, to: file)
            completionHandler(file, entry, nil)
        }, failed: { completionHandler(nil, nil, $0) })
    }

    func createItem(basedOn template: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?, options: NSFileProviderCreateItemOptions,
                    request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let name = template.filename, parent = template.parentItemIdentifier, isFolder = template.contentType == .folder
        let modified = template.contentModificationDate ?? nil
        return run({ cloud in
            let folder = try await cloud.entry(parent).item
            guard RemotePath.isSafeName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
            var path = RemotePath.join(folder.path, name)
            if isFolder {
                do { try await cloud.client.createFolder(path) }
                // iOS сверяет уже существующее после переподключения: папка та же.
                catch CloudError.alreadyExists where options.contains(.mayAlreadyExist) {}
            } else if let url {
                path = try await cloud.client.uploadKeepingBoth(url, name: name, to: folder.path, modified: modified, skipIdentical: options.contains(.mayAlreadyExist))
            } else { throw CocoaError(.featureUnsupported) }
            completionHandler(cloud.entry(try await cloud.client.item(at: path), in: folder), [], false, nil)
        }, failed: { completionHandler(nil, [], false, $0) })
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields, contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        let id = item.itemIdentifier, name = item.filename, parent = item.parentItemIdentifier
        let modified = item.contentModificationDate ?? nil
        let base = String(decoding: version.contentVersion, as: UTF8.self)
        return run({ cloud in
            var now = try await cloud.entry(id).item
            if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier) {
                // Корзина iPhone нам не нужна: у сервера своя.
                if parent == .trashContainer { throw NSFileProviderError(.cannotSynchronize) }
                let folder = changedFields.contains(.parentItemIdentifier) ? try await cloud.entry(parent).item.path : RemotePath.parent(now.path)
                let target = RemotePath.join(folder, name)
                if target != now.path {
                    try await cloud.client.move(now.path, to: target)
                    now = try await cloud.client.item(at: target)
                }
            }
            if changedFields.contains(.contents), let newContents {
                do {
                    try await cloud.client.upload(newContents, to: now.path, modified: modified, overwrite: .ifMatches(base.isEmpty ? now.etag : base))
                } catch CloudError.changedOnServer {
                    // Файл успели изменить на сервере: оставляем обе версии.
                    let ext = (now.name as NSString).pathExtension, stem = (now.name as NSString).deletingPathExtension
                    try await cloud.client.uploadKeepingBoth(newContents, name: stem + tr(" (с iPhone)") + (ext.isEmpty ? "" : "." + ext), to: RemotePath.parent(now.path), modified: modified)
                }
                now = try await cloud.client.item(at: now.path)
            }
            let folder = try await cloud.client.item(at: RemotePath.parent(now.path))
            completionHandler(cloud.entry(now, in: folder), [], changedFields.contains(.contents) && newContents != nil, nil)
        }, failed: { completionHandler(nil, [], false, $0) })
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion, options: NSFileProviderDeleteItemOptions,
                    request: NSFileProviderRequest, completionHandler: @escaping (Error?) -> Void) -> Progress {
        run({ cloud in
            do {
                let item = try await cloud.entry(identifier).item
                try await cloud.client.delete(item.path)
            } catch CloudError.notFound {}
            completionHandler(nil)
        }, failed: { completionHandler($0) })
    }

    func enumerator(for container: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        guard let cloud else { throw NSFileProviderError(.notAuthenticated) }
        if container == .trashContainer { throw CocoaError(.featureUnsupported) }
        return FolderReader(cloud: cloud, container: container)
    }
}

/// Связь с сервером и перевод его файлов на язык «Файлов».
final class Cloud: Sendable {
    let client: CloudClient
    let login: SharedLogin

    init?() {
        guard let login = SharedLogin.read(), let client = login.client() else { return nil }
        self.login = login
        self.client = client
    }

    func entry(_ id: NSFileProviderItemIdentifier) async throws -> Entry {
        if id == .rootContainer { return Entry(item: try await client.item(at: ""), id: .rootContainer, parent: .rootContainer) }
        let item = try await client.item(withID: id.rawValue)
        guard login.shows(item.path) else { throw CloudError.notFound }
        return entry(item, in: try await client.item(at: RemotePath.parent(item.path)))
    }

    func entry(_ item: RemoteItem, in folder: RemoteItem) -> Entry {
        Entry(item: item, id: NSFileProviderItemIdentifier(item.fileID), parent: folder.path.isEmpty ? .rootContainer : NSFileProviderItemIdentifier(folder.fileID))
    }

    static func translate(_ error: Error) -> Error {
        switch error {
        case CloudError.notFound: NSFileProviderError(.noSuchItem)
        case CloudError.unauthorized: NSFileProviderError(.notAuthenticated)
        case CloudError.alreadyExists: NSFileProviderError(.filenameCollision)
        case CloudError.noSpace: NSFileProviderError(.insufficientQuota)
        case CloudError.forbidden: CocoaError(.fileWriteNoPermission)
        case is URLError, CloudError.maintenance: NSFileProviderError(.serverUnreachable)
        case is CancellationError: CocoaError(.userCancelled)
        case is CloudError: NSFileProviderError(.cannotSynchronize)
        default: error
        }
    }
}

final class Entry: NSObject, NSFileProviderItem {
    let item: RemoteItem
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier

    init(item: RemoteItem, id: NSFileProviderItemIdentifier, parent: NSFileProviderItemIdentifier) {
        self.item = item
        itemIdentifier = id
        parentItemIdentifier = parent
    }

    var filename: String { item.path.isEmpty ? "Nextcloud" : item.name }
    var contentType: UTType { item.isFolder ? .folder : UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data }
    var documentSize: NSNumber? { item.isFolder ? nil : NSNumber(value: item.size) }
    var contentModificationDate: Date? { item.modified == .distantPast ? nil : item.modified }
    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: Data(item.etag.utf8), metadataVersion: Data((item.etag + "/" + item.path).utf8))
    }

    var capabilities: NSFileProviderItemCapabilities {
        var result: NSFileProviderItemCapabilities = [.allowsReading]
        if item.isFolder {
            result.insert(.allowsContentEnumerating)
            if item.canCreateInside { result.insert(.allowsAddingSubItems) }
        } else if item.permissions.isEmpty || item.permissions.contains("W") { result.insert(.allowsWriting) }
        guard itemIdentifier != .rootContainer else { return result }
        if item.canRename { result.insert(.allowsRenaming) }
        if item.canMove { result.insert(.allowsReparenting) }
        if item.canDelete { result.insert(.allowsDeleting) }
        return result
    }
}

final class FolderReader: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private let cloud: Cloud
    private let container: NSFileProviderItemIdentifier

    init(cloud: Cloud, container: NSFileProviderItemIdentifier) {
        self.cloud = cloud
        self.container = container
    }

    func invalidate() {}

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        // Общего списка изменений у сервера нет, папки перечитываются, когда их открывают.
        guard container != .workingSet else { return observer.finishEnumerating(upTo: nil) }
        Task {
            do {
                let folder = try await cloud.entry(container).item
                let (own, children) = try await cloud.client.list(folder.path)
                observer.didEnumerate(children.filter { cloud.login.shows($0.path) && !$0.fileID.isEmpty }.map { cloud.entry($0, in: own) })
                observer.finishEnumerating(upTo: nil)
            } catch { observer.finishEnumeratingWithError(Cloud.translate(error)) }
        }
    }

    /// Метка папки на сервере меняется при любой правке внутри неё.
    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        guard container != .workingSet else { return completionHandler(NSFileProviderSyncAnchor(Data("all".utf8))) }
        Task {
            let etag = try? await cloud.entry(container).item.etag
            completionHandler(etag.map { NSFileProviderSyncAnchor(Data($0.utf8)) })
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        guard container != .workingSet else { return observer.finishEnumeratingChanges(upTo: anchor, moreComing: false) }
        Task {
            do {
                let etag = try await cloud.entry(container).item.etag
                if Data(etag.utf8) == anchor.rawValue { observer.finishEnumeratingChanges(upTo: anchor, moreComing: false) }
                // Что именно изменилось, сервер не говорит: просим систему прочитать папку заново.
                else { observer.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired)) }
            } catch { observer.finishEnumeratingWithError(Cloud.translate(error)) }
        }
    }
}
