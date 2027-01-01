import CloudCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// «Поделиться» из любого приложения: выбрать папку и отправить.
@objc(ShareController)
final class ShareController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let items = (extensionContext?.inputItems as? [NSExtensionItem])?.flatMap { $0.attachments ?? [] } ?? []
        let page = UIHostingController(rootView: SharePage(model: ShareModel(items)) { [weak self] sent in
            if sent { self?.extensionContext?.completeRequest(returningItems: nil) }
            else { self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled)) }
        })
        addChild(page)
        page.view.frame = view.bounds
        page.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(page.view)
        page.didMove(toParent: self)
    }
}

@MainActor @Observable
final class ShareModel {
    let login = SharedLogin.read()
    let count: Int
    private(set) var sending = false
    private(set) var done = 0
    private(set) var progress = 0.0
    private(set) var problem: String?
    @ObservationIgnored private var items: [NSItemProvider]
    @ObservationIgnored private(set) var client: CloudClient?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ items: [NSItemProvider]) {
        self.items = items
        count = items.count
        client = login?.client()
    }

    func send(to folder: String, finished: @escaping () -> Void) {
        guard let client, !sending else { return }
        sending = true
        problem = nil
        task = Task {
            do {
                // Уже отправленное при повторе не дублируем.
                while done < items.count {
                    let file = try await Self.copy(items[done])
                    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                    progress = 0
                    try await client.uploadKeepingBoth(file, name: file.lastPathComponent, to: folder, skipIdentical: true) { [weak self] value in
                        Task { @MainActor in self?.progress = value }
                    }
                    done += 1
                }
                finished()
            } catch { if !error.isCancellation { problem = error.russian } }
            sending = false
        }
    }

    func cancel() { task?.cancel() }

    /// Система удаляет свой файл сразу после ответа, поэтому копируем его внутри.
    nonisolated private static func copy(_ item: NSItemProvider) async throws -> URL {
        let types = item.registeredTypeIdentifiers.compactMap { UTType($0) }
        guard let type = types.first(where: { $0.conforms(to: .data) }) ?? types.first else { throw CocoaError(.fileReadUnknown) }
        return try await withCheckedThrowingContinuation { answer in
            item.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                do {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let name = RemotePath.isSafeName(url.lastPathComponent) ? url.lastPathComponent : tr("Файл.") + (type.preferredFilenameExtension ?? "bin")
                    let place = folder.appending(path: name)
                    try FileManager.default.copyItem(at: url, to: place)
                    answer.resume(returning: place)
                } catch { answer.resume(throwing: error) }
            }
        }
    }
}

private struct SharePage: View {
    @State var model: ShareModel
    let close: (Bool) -> Void
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let login = model.login, let client = model.client {
                    FolderLevel(folder: "", login: login, client: client)
                        .navigationDestination(for: String.self) { FolderLevel(folder: $0, login: login, client: client) }
                } else {
                    ContentUnavailableView(tr("Сначала войдите"), systemImage: "person.crop.circle", description: Text(tr("Откройте приложение Nextcloud и войдите на свой сервер.")))
                }
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(tr("Отменить")) { model.cancel(); close(false) } } }
        }
        .safeAreaInset(edge: .bottom) {
            if model.client != nil {
                VStack(spacing: 10) {
                    if let problem = model.problem { Text(problem).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center) }
                    if model.sending {
                        ProgressView(value: (Double(model.done) + model.progress) / Double(max(model.count, 1)))
                        Text(tr("Отправлено \(model.done) из \(model.count)")).font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Button { model.send(to: path.last ?? "") { close(true) } } label: {
                            Text(path.last.map { tr("Сохранить в «\(RemotePath.name($0))»") } ?? tr("Сохранить в «Файлы»")).font(.headline).lineLimit(1).frame(maxWidth: .infinity, minHeight: 30)
                        }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 12).background(.bar)
            }
        }
        .disabled(model.count == 0)
        .tint(Color(red: 0, green: 0.65, blue: 0.42))
    }
}

private struct FolderLevel: View {
    let folder: String
    let login: SharedLogin
    let client: CloudClient
    @State private var folders: [RemoteItem]?
    @State private var problem: String?

    var body: some View {
        List(folders ?? []) { item in NavigationLink(value: item.path) { Label(item.name, systemImage: "folder.fill").lineLimit(1) } }
            .listStyle(.plain)
            .overlay {
                if let problem { ContentUnavailableView(tr("Не получилось"), systemImage: "wifi.exclamationmark", description: Text(problem)) }
                else if folders == nil { ProgressView() }
                else if folders?.isEmpty == true { ContentUnavailableView(tr("Внутри нет папок"), systemImage: "folder") }
            }
            .navigationTitle(folder.isEmpty ? tr("Куда сохранить") : RemotePath.name(folder))
            .navigationBarTitleDisplayMode(.inline)
            .task {
                do {
                    folders = try await client.list(folder).children.filter { $0.isFolder && login.shows($0.path) }
                        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                } catch { if !error.isCancellation { problem = error.russian } }
            }
    }
}
