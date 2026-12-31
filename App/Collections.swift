import CloudCore
import SwiftUI

/// Списки не по папкам: недавние, избранное, доступы.
struct CollectionView: View {
    enum Kind: Hashable {
        case recent, favorites, sharedByMe, sharedWithMe

        var title: String {
            switch self {
            case .recent: "Недавние"
            case .favorites: "Избранное"
            case .sharedByMe: "Я поделился"
            case .sharedWithMe: "Поделились со мной"
            }
        }

        var symbol: String {
            switch self {
            case .recent: "clock"
            case .favorites: "star"
            case .sharedByMe: "person.2"
            case .sharedWithMe: "person.crop.circle.badge.checkmark"
            }
        }

        var empty: String {
            switch self {
            case .recent: "Здесь появятся файлы, которые недавно менялись."
            case .favorites: "Отметьте файл или папку звёздочкой, и они будут здесь."
            case .sharedByMe: "Здесь будет всё, к чему вы дали доступ."
            case .sharedWithMe: "Здесь будет то, чем с вами поделились другие люди на сервере."
            }
        }
    }

    @Environment(Session.self) private var session
    let kind: Kind
    let push: (FilesRoute) -> Void
    @State private var items: [RemoteItem] = []
    @State private var loaded = false
    @State private var problem: String?

    var body: some View {
        let shown = session.hidden.visible(items)
        List(shown) { ItemRow(item: $0, push: push, showsPlace: true) }
            .listStyle(.plain)
            .overlay {
                if shown.isEmpty {
                    if !loaded { ProgressView() }
                    else if let problem { ContentUnavailableView("Не получилось", systemImage: "wifi.exclamationmark", description: Text(problem)) }
                    else { ContentUnavailableView("Пока пусто", systemImage: kind.symbol, description: Text(kind.empty)) }
                }
            }
            .refreshable { await load() }
            .task(id: session.revision) { await load() }
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.inline)
    }

    private func load() async {
        do {
            switch kind {
            case .recent: items = try await session.client.recent()
            case .favorites: items = try await session.client.favorites()
            case .sharedByMe, .sharedWithMe: items = try await shared()
            }
            problem = nil
        } catch {
            guard !error.isCancellation else { return }
            problem = error.russian
        }
        loaded = true
    }

    /// Список доступов не говорит ни размера, ни прав, поэтому спрашиваем о каждом файле отдельно, по несколько сразу.
    private func shared() async throws -> [RemoteItem] {
        let client = session.client
        var seen = Set<String>()
        let paths = try await client.allShares(withMe: kind == .sharedWithMe).map(\.path).filter { !$0.isEmpty && seen.insert($0).inserted }
        var found: [String: RemoteItem] = [:]
        for start in stride(from: 0, to: paths.count, by: 6) {
            await withTaskGroup(of: RemoteItem?.self) { group in
                for path in paths[start..<min(start + 6, paths.count)] { group.addTask { try? await client.item(at: path) } }
                for await item in group { if let item { found[item.path] = item } }
            }
        }
        return paths.compactMap { found[$0] }
    }
}

struct TrashView: View {
    @Environment(Session.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var items: [TrashItem] = []
    @State private var loaded = false
    @State private var problem: String?
    @State private var emptying = false
    @State private var doomed: TrashItem?

    /// То, что лежало в скрытой папке, не показываем и здесь.
    private var visible: [TrashItem] { items.filter { !session.hidden.covers($0.originalPath) } }

    var body: some View {
        List(visible) { item in
            HStack(spacing: 16) {
                if item.isFolder { FolderIcon(accent: settings.accent) } else { FileIcon(kind: FileKind(name: item.name, type: item.contentType)) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Text(detail(item)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("Вернуть") { restore(item) }.buttonStyle(.bordered).buttonBorderShape(.capsule).font(.subheadline.weight(.semibold))
            }
            .frame(minHeight: 46)
            .swipeActions(allowsFullSwipe: false) { Button("Удалить", systemImage: "trash") { doomed = item }.tint(.red) }
            .contextMenu {
                Button("Вернуть", systemImage: "arrow.uturn.backward") { restore(item) }
                Button("Удалить навсегда", systemImage: "trash", role: .destructive) { doomed = item }
            }
        }
        .listStyle(.plain)
        .overlay {
            if visible.isEmpty {
                if !loaded { ProgressView() }
                else if let problem { ContentUnavailableView("Корзина не открылась", systemImage: "wifi.exclamationmark", description: Text(problem)) }
                else { ContentUnavailableView("Корзина пуста", systemImage: "trash") }
            }
        }
        .refreshable { await load() }
        .task(id: session.revision) { await load() }
        .navigationTitle("Корзина")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if !items.isEmpty { Button("Очистить") { emptying = true } } }
        .confirmationDialog("Удалить всё из корзины навсегда?", isPresented: $emptying, titleVisibility: .visible) {
            Button("Очистить корзину", role: .destructive) { session.perform { try await $0.emptyTrash() } }
            Button("Отменить", role: .cancel) {}
        } message: { Text(items.count == visible.count ? "Вернуть файлы после этого нельзя." : "Вернуть файлы после этого нельзя. Удалятся и файлы из скрытых папок.") }
        .confirmationDialog("Удалить «\(doomed?.name ?? "")» навсегда?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }),
                            titleVisibility: .visible, presenting: doomed) { item in
            Button("Удалить", role: .destructive) { session.perform { try await $0.deleteForever(item) } }
            Button("Отменить", role: .cancel) {}
        }
    }

    private func detail(_ item: TrashItem) -> String {
        let folder = RemotePath.parent(item.originalPath)
        return (folder.isEmpty ? "Файлы" : folder) + ", " + item.deleted.formatted(.relative(presentation: .named))
    }

    private func restore(_ item: TrashItem) { session.perform { try await $0.restore(item) } }

    private func load() async {
        do {
            items = try await session.client.trash()
            problem = nil
        } catch CloudError.notFound {
            items = []
            problem = "На этом сервере корзина выключена."
        } catch {
            guard !error.isCancellation else { return }
            problem = error.russian
        }
        loaded = true
    }
}
