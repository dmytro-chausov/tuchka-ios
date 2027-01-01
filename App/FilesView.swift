import CloudCore
import PhotosUI
import SwiftUI

enum FilesRoute: Hashable {
    case folder(String)
    case search
    case collection(CollectionView.Kind)
    case offline
    case trash
    case feed
    case journal
    case space
    case music
    /// Скрытая папка, открытая после пин-кода.
    case hidden(String)
}

struct FilesTab: View {
    @Environment(UploadQueue.self) private var uploads
    @State private var path = Self.initialPath

    private static var initialPath: [FilesRoute] {
        #if DEBUG
        if let folder = UserDefaults.standard.string(forKey: "tuchkaFolder") { return [.folder(folder)] }
        #endif
        return []
    }

    var body: some View {
        NavigationStack(path: $path) {
            FolderView(path: "", push: { path.append($0) })
                .navigationDestination(for: FilesRoute.self) { FilesDestination(route: $0, push: { path.append($0) }) }
        }
        .safeAreaInset(edge: .bottom) {
            if let item = uploads.current { UploadBanner(name: item.name, remaining: uploads.remaining, progress: uploads.progress, stop: uploads.stop) }
        }
        .animation(.smooth, value: uploads.current?.id)
    }
}

/// Экран по адресу: одинаково для вкладок «Файлы» и «Аккаунт».
struct FilesDestination: View {
    let route: FilesRoute
    let push: (FilesRoute) -> Void

    var body: some View {
        switch route {
        case .folder(let folder): FolderView(path: folder, push: push)
        case .search: SearchView(push: push)
        case .collection(let kind): CollectionView(kind: kind, push: push)
        case .offline: OfflineView(push: push)
        case .trash: TrashView()
        case .space: SpaceView(push: push)
        case .music: MusicView()
        case .feed: FeedView()
        case .journal: JournalView()
        case .hidden: EmptyView()
        }
    }
}

private struct UploadBanner: View {
    let name: String
    let remaining: Int
    let progress: Double
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            ProgressRing(value: progress).frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(remaining > 1 ? tr("Отправляю, осталось \(remaining)") : tr("Отправляю на сервер")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(tr("Остановить"), systemImage: "xmark", action: stop).labelStyle(.iconOnly).foregroundStyle(.secondary).frame(width: 44, height: 44)
        }
        .padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 6)
        .background(.regularMaterial, in: .capsule)
        .padding(.horizontal, 16).padding(.bottom, 8)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// Список папки: сначала показываем запомненный, затем свежий с сервера.
@MainActor @Observable
final class FolderModel {
    private(set) var items: [RemoteItem] = []
    private(set) var folder: RemoteItem?
    private(set) var loaded = false
    private(set) var problem: String?
    let path: String

    private struct Listing: Codable { var folder: RemoteItem; var children: [RemoteItem] }

    init(path: String) { self.path = path }

    func load(_ client: CloudClient) async {
        let file = Cache.url("listings", client.account.id + "/" + path)
        if !loaded, items.isEmpty, let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Listing.self, from: data) {
            folder = saved.folder
            items = saved.children
        }
        do {
            let listing = try await client.list(path)
            folder = listing.folder
            items = listing.children
            problem = nil
            loaded = true
            if let data = try? JSONEncoder().encode(Listing(folder: listing.folder, children: listing.children)) { Cache.write(data, to: file) }
        } catch {
            guard !error.isCancellation else { return }
            problem = error.russian
            if case CloudError.notFound = error { items = [] }
            loaded = true
        }
    }

    func sorted(_ sorting: AppSettings.Sorting) -> [RemoteItem] {
        items.filter { !$0.name.hasPrefix(".") }.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            switch sorting {
            case .modified where a.modified != b.modified: return a.modified > b.modified
            case .size where a.size != b.size: return a.size > b.size
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }
}

struct FolderView: View {
    @Environment(Session.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var model: FolderModel
    @State private var naming = false
    @State private var newName = ""
    @State private var choosingFiles = false
    @State private var choosingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var kind: Documents.Kind?
    @State private var capture: Capture?
    @State private var recording = false
    /// Не nil, пока человек отмечает файлы.
    @State private var selection: Set<String>?
    let revealsHidden: Bool
    let push: (FilesRoute) -> Void

    init(path: String, revealsHidden: Bool = false, push: @escaping (FilesRoute) -> Void) {
        self.revealsHidden = revealsHidden
        _model = State(initialValue: FolderModel(path: path))
        self.push = push
    }

    private enum Capture: Identifiable { case camera, scanner; var id: Self { self } }

    private var isRoot: Bool { model.path.isEmpty }

    var body: some View {
        let sorted = model.sorted(settings.sorting)
        let items = revealsHidden ? sorted : session.hidden.visible(sorted)
        List {
            if isRoot, let storage = settings.storage {
                StorageBar(storage: storage, accent: settings.accent)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 22, trailing: 20))
            }
            if isRoot { ContinueWatching().listRowInsets(EdgeInsets()).listRowSeparator(.hidden) }
            if let problem = model.problem, !items.isEmpty {
                Label(problem, systemImage: "wifi.exclamationmark").font(.subheadline).foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            }
            ForEach(items) { item in
                Group {
                    if selection == nil { ItemRow(item: item, push: push, among: { items }) } else { SelectableRow(item: item, selection: $selection) }
                }
                .listRowSeparator(item.id == items.first?.id ? .hidden : .automatic, edges: .top)
            }
        }
        .listStyle(.plain)
        .overlay {
            if items.isEmpty {
                if !model.loaded { ProgressView() }
                else if let problem = model.problem {
                    ContentUnavailableView {
                        Label(tr("Папка не открылась"), systemImage: "wifi.exclamationmark")
                    } description: { Text(problem) } actions: {
                        Button(tr("Повторить")) { Task { await reload() } }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                    }
                } else if !isRoot {
                    ContentUnavailableView(tr("Здесь пока пусто"), systemImage: "folder", description: Text(tr("Добавьте файлы кнопкой с плюсом.")))
                }
            }
        }
        .refreshable { await reload() }
        .task(id: session.revision) { await reload() }
        .navigationTitle(isRoot ? tr("Файлы") : RemotePath.name(model.path))
        .navigationBarTitleDisplayMode(isRoot ? .large : .inline)
        .safeAreaInset(edge: .bottom) {
            if let selection { SelectionBar(items: items.filter { selection.contains($0.id) }, finish: { self.selection = nil }) }
        }
        .animation(.snappy, value: selection == nil)
        .navigationBarBackButtonHidden(selection != nil)
        .toolbar {
            if let selection {
                ToolbarItem(placement: .topBarLeading) {
                    Button(selection.count == items.count ? tr("Снять все") : tr("Все")) { self.selection = selection.count == items.count ? [] : Set(items.map(\.id)) }
                }
                ToolbarItem(placement: .topBarTrailing) { Button(tr("Готово")) { self.selection = nil }.fontWeight(.semibold) }
            } else { tools(hasItems: !items.isEmpty) }
        }
        .fullScreenCover(item: $capture) { kind in
            Group {
                switch kind {
                case .camera: CameraView(done: captured)
                case .scanner: ScannerView(done: captured)
                }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $recording) { RecorderView(done: captured) }
        .alert(tr("Новая папка"), isPresented: $naming) {
            TextField(tr("Название"), text: $newName)
            Button(tr("Создать")) { create() }
            Button(tr("Отменить"), role: .cancel) {}
        }
        .alert(kind?.title ?? "", isPresented: Binding(get: { kind != nil }, set: { if !$0 { kind = nil } }), presenting: kind) { kind in
            TextField(tr("Название"), text: $newName)
            Button(tr("Создать")) { Task { await session.documents.create(kind, named: newName, in: model.path) } }
            Button(tr("Отменить"), role: .cancel) {}
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { session.uploads.add(files: urls, to: model.path) }
        }
        .photosPicker(isPresented: $choosingPhotos, selection: $photos, preferredItemEncoding: .current)
        .onChange(of: photos) { _, picked in
            guard !picked.isEmpty else { return }
            session.uploads.add(photos: picked, to: model.path)
            photos = []
        }
    }

    @ToolbarContentBuilder private func tools(hasItems: Bool) -> some ToolbarContent {
        if !revealsHidden {
            ToolbarItem(placement: .topBarTrailing) {
                Button(tr("Поиск"), systemImage: "magnifyingglass") { push(.search) }
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu(tr("Добавить"), systemImage: "plus") {
                if !session.documents.kinds.isEmpty {
                    Section(tr("Создать")) {
                        ForEach(session.documents.kinds) { item in
                            Button(item.title, systemImage: item.symbol) { newName = item.fileName; kind = item }
                        }
                    }
                    .disabled(model.folder?.canCreateInside == false)
                }
                Section {
                    Button(tr("Фото и видео"), systemImage: "photo") { choosingPhotos = true }
                    Button(tr("Файлы"), systemImage: "doc") { choosingFiles = true }
                    if CameraView.isAvailable { Button(tr("Снять на камеру"), systemImage: "camera") { capture = .camera } }
                    if ScannerView.isAvailable { Button(tr("Отсканировать в PDF"), systemImage: "doc.viewfinder") { capture = .scanner } }
                    Button(tr("Записать голос"), systemImage: "mic") { recording = true }
                    Button(tr("Новая папка"), systemImage: "folder.badge.plus") { newName = ""; naming = true }
                }
                .disabled(model.folder?.canCreateInside == false)
                if hasItems { Button(tr("Выбрать файлы"), systemImage: "checkmark.circle") { selection = [] } }
                Picker(tr("Порядок"), selection: Bindable(settings).sorting) {
                    ForEach(AppSettings.Sorting.allCases) { Text($0.title).tag($0) }
                }
            }
        }
    }

    private func captured(_ file: URL?) {
        capture = nil
        if let file { session.uploads.add(captured: file, to: model.path) }
    }

    private func create() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RemotePath.isSafeName(name) else { return }
        session.perform { try await $0.createFolder(RemotePath.join(model.path, name)) }
    }

    private func reload() async {
        await model.load(session.client)
        session.hidden.notice(model.items)
        if isRoot { await session.refreshStorage() }
    }
}

/// Значок файла; у фото, видео и PDF его сменяет миниатюра.
private struct FileThumbnail: View {
    @Environment(Session.self) private var session
    let item: RemoteItem
    @State private var image: UIImage?

    var body: some View {
        let kind = FileKind(name: item.name, type: item.contentType)
        FileIcon(kind: kind)
            .opacity(image == nil ? 1 : 0)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill().frame(width: 41, height: 41).clipShape(.rect(cornerRadius: 9))
                        .overlay {
                            if kind == .video { Image(systemName: "play.fill").font(.caption2).foregroundStyle(.white).shadow(radius: 2) }
                        }
                }
            }
            .task(id: item.id + item.etag) {
                image = nil
                if kind == .image || kind == .video || (kind == .pdf && item.hasPreview) {
                    image = await Thumbnails.shared.image(for: item, client: session.client)
                }
            }
    }
}

/// Значок, имя и подпись файла.
struct ItemLabel: View {
    @Environment(AppSettings.self) private var settings
    @Environment(OfflineStore.self) private var offline
    let item: RemoteItem
    var showsPlace = false
    var showsArrow = true

    var body: some View {
        HStack(spacing: 16) {
            if item.isFolder { FolderIcon(accent: settings.accent) } else { FileThumbnail(item: item) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    if item.isFavorite {
                        Image(systemName: "star.fill").font(.caption2).foregroundStyle(settings.accent.extra).accessibilityLabel(tr("В избранном"))
                    }
                    if offline.contains(item) {
                        Image(systemName: "arrow.down.circle.fill").font(.caption2).foregroundStyle(.tint).accessibilityLabel(tr("Хранится на iPhone"))
                    }
                }
                Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if item.isFolder, showsArrow {
                Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
    }

    private var detail: String {
        if showsPlace {
            let parent = RemotePath.parent(item.path)
            return parent.isEmpty ? tr("Файлы") : parent
        }
        if item.isFolder { return item.childCount.map { $0 == 0 ? tr("Пусто") : plural($0, tr("объект"), tr("объекта"), tr("объектов")) } ?? item.size.bytes }
        return item.size.bytes + ", " + item.modified.formatted(date: .abbreviated, time: .omitted)
    }
}

private struct SelectableRow: View {
    let item: RemoteItem
    @Binding var selection: Set<String>?

    var body: some View {
        let chosen = selection?.contains(item.id) == true
        Button { if chosen { selection?.remove(item.id) } else { selection?.insert(item.id) } } label: {
            HStack(spacing: 14) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(chosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                ItemLabel(item: item, showsArrow: false)
            }
            .frame(minHeight: 46).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .listRowInsets(EdgeInsets(top: 9, leading: 20, bottom: 9, trailing: 20))
    }
}

/// Что сделать со всеми отмеченными.
private struct SelectionBar: View {
    @Environment(Session.self) private var session
    let items: [RemoteItem]
    let finish: () -> Void
    @State private var moving = false
    @State private var deleting = false

    var body: some View {
        let files = items.filter { !$0.isFolder }
        HStack {
            button(tr("Отправить"), "square.and.arrow.up", files.isEmpty || files.count != items.count) { session.opener.send(files); finish() }
            button(tr("Перенести"), "folder", !items.allSatisfy(\.canMove)) { moving = true }
            button(tr("В избранное"), "star", false) {
                each { client, item in try await client.setFavorite(item.path, true) }
            }
            button(tr("На iPhone"), "arrow.down.circle", files.isEmpty || files.count != items.count) { session.offline.add(files); finish() }
            button(tr("В ZIP"), "doc.zipper", false) { session.compress(items); finish() }
            button(tr("Удалить"), "trash", !items.allSatisfy(\.canDelete)) { deleting = true }
        }
        .disabled(items.isEmpty)
        .padding(.horizontal, 8).padding(.vertical, 8)
        .background(.regularMaterial, in: .rect(cornerRadius: 26))
        .padding(.horizontal, 16).padding(.bottom, 8)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .confirmationDialog(tr("Удалить \(plural(items.count, tr("объект"), tr("объекта"), tr("объектов")))?"), isPresented: $deleting, titleVisibility: .visible) {
            Button(tr("Удалить"), role: .destructive) { each { client, item in try await client.delete(item.path) } }
            Button(tr("Отменить"), role: .cancel) {}
        } message: { Text(tr("Удалится и на сервере. Вернуть можно из корзины.")) }
        .sheet(isPresented: $moving) {
            FolderPicker(title: tr("Куда перенести"), action: tr("Перенести сюда"), obstacle: { target in
                if items.contains(where: { RemotePath.parent($0.path) == target }) { return tr("Файлы уже в этой папке.") }
                if items.contains(where: { $0.path == target || RemotePath.isInside(target, $0.path) }) { return tr("Папку нельзя перенести в неё же.") }
                return nil
            }) { target in
                let chosen = items
                session.moveAll(chosen, to: target)
                finish()
            }
        }
    }

    private func button(_ title: String, _ symbol: String, _ off: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title3).frame(height: 24)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
        }
        .disabled(off)
    }

    private func each(_ work: @escaping @Sendable (CloudClient, RemoteItem) async throws -> Void) {
        let chosen = items
        session.perform { client in for item in chosen { try await work(client, item) } }
        finish()
    }
}

struct ItemRow: View {
    @Environment(AppModel.self) private var app
    @Environment(Session.self) private var session
    @Environment(AppSettings.self) private var settings
    let item: RemoteItem
    let push: (FilesRoute) -> Void
    var showsPlace = false
    /// Соседи по папке: фото листаются.
    var among: () -> [RemoteItem] = { [] }
    @State private var renaming = false
    @State private var newName = ""
    @State private var deleting = false
    @State private var moving = false

    var body: some View {
        HStack(spacing: 0) {
            Button {
                if item.isFolder { push(session.hidden.covers(item.path) ? .hidden(item.path) : .folder(item.path)) }
                else if session.documents.opensInEditor(item) { session.documents.open(item) }
                else { session.opener.open(item, among: among()) }
            } label: {
                ItemLabel(item: item, showsPlace: showsPlace)
                .frame(minHeight: 46)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if !item.isFolder {
                Menu { actions } label: {
                    Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(.rect)
                }
                .accessibilityLabel(tr("Действия"))
                .padding(.trailing, -12)
            }
        }
        .listRowInsets(EdgeInsets(top: 9, leading: 20, bottom: 9, trailing: 20))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 57 }
        .contextMenu { actions }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if item.canDelete { Button(tr("Удалить"), systemImage: "trash") { deleting = true }.tint(.red) }
            if item.canShare { Button(tr("Ссылка"), systemImage: "link") { session.shareLink(for: item) }.tint(settings.accent.bottom) }
        }
        .swipeActions(edge: .leading) {
            Button(item.isFavorite ? tr("Убрать") : tr("В избранное"), systemImage: item.isFavorite ? "star.slash" : "star") { toggleFavorite() }
                .tint(Color(hex: 0xf2a900))
        }
        .alert(tr("Новое имя"), isPresented: $renaming) {
            TextField(tr("Имя"), text: $newName)
            Button(tr("Переименовать")) { rename() }
            Button(tr("Отменить"), role: .cancel) {}
        }
        .confirmationDialog(tr("Удалить «\(item.name)»?"), isPresented: $deleting, titleVisibility: .visible) {
            Button(tr("Удалить"), role: .destructive) { session.perform { [item] in try await $0.delete(item.path) } }
            Button(tr("Отменить"), role: .cancel) {}
        } message: { Text(tr("Удалится и на сервере. Вернуть можно из корзины на вкладке «Аккаунт».")) }
        .sheet(isPresented: $moving) {
            FolderPicker(title: tr("Куда перенести"), action: tr("Перенести сюда"), obstacle: { target in
                if target == RemotePath.parent(item.path) { return tr("Файл уже в этой папке.") }
                if target == item.path || RemotePath.isInside(target, item.path) { return tr("Папку нельзя перенести в неё же.") }
                return nil
            }) { target in
                session.move(item, to: RemotePath.join(target, item.name))
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if let editor = session.documents.editor(for: item) {
            Button(tr("Править в \(editor.name)"), systemImage: "square.and.pencil") { session.documents.open(item) }
            if session.documents.opensInEditor(item) { Button(tr("Быстрый просмотр"), systemImage: "eye") { session.opener.open(item) } }
        }
        if item.canShare { Button(tr("Ссылка на сервер"), systemImage: "link") { session.shareLink(for: item) } }
        if !item.isFolder { Button(tr("Отправить файл"), systemImage: "square.and.arrow.up") { session.opener.send([item]) } }
        Button(tr("Доступ и комментарии"), systemImage: "person.2") { session.details = .init(item: item, page: .access) }
        if !item.isFolder {
            Button(tr("Прежние версии"), systemImage: "clock.arrow.circlepath") { session.details = .init(item: item, page: .versions) }
            Button(session.offline.contains(item) ? tr("Не хранить на iPhone") : tr("Хранить на iPhone"), systemImage: "arrow.down.circle") { session.offline.toggle(item) }
        }
        Button(item.isFavorite ? tr("Убрать из избранного") : tr("В избранное"), systemImage: item.isFavorite ? "star.slash" : "star") { toggleFavorite() }
        if item.canRename { Button(tr("Переименовать"), systemImage: "pencil") { newName = item.name; renaming = true } }
        if item.canMove { Button(tr("Перенести"), systemImage: "folder") { moving = true } }
        Button(tr("Сжать в ZIP"), systemImage: "doc.zipper") { session.compress([item]) }
        if item.isFolder {
            Button(tr("Синхронизировать с iPhone"), systemImage: "arrow.triangle.2.circlepath") { session.sync.add(remote: item.path) }
                .disabled(session.sync.obstacle(for: item.path) != nil)
            if !session.hidden.covers(item.path) {
                Button(tr("Скрыть"), systemImage: "eye.slash") { hide() }
            }
        }
        if item.canDelete { Button(tr("Удалить"), systemImage: "trash", role: .destructive) { deleting = true } }
    }

    private func hide() {
        if session.sync.pairs.contains(where: { $0.remote == item.path || RemotePath.isInside($0.remote, item.path) || RemotePath.isInside(item.path, $0.remote) }) {
            app.message = tr("Эта папка синхронизируется и видна в «Файлах» iPhone. Сначала уберите её на вкладке «Папки».")
        } else { session.hidden.hide(item) }
    }

    private func toggleFavorite() { session.perform { [item] in try await $0.setFavorite(item.path, !item.isFavorite) } }

    private func rename() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != item.name, RemotePath.isSafeName(name) else { return }
        session.move(item, to: RemotePath.join(RemotePath.parent(item.path), name))
    }
}

/// Пока запрос пуст, показывает избранное.
struct SearchView: View {
    @Environment(Session.self) private var session
    let push: (FilesRoute) -> Void
    @State private var text = ""
    @State private var results: [RemoteItem] = []
    @State private var onPictures: [RemoteItem] = []
    @State private var busy = true
    @State private var problem: String?
    @State private var active = true

    private struct Request: Hashable { let text: String; let revision: Int }
    private var query: String { text.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        List {
            if query.isEmpty, !results.isEmpty {
                Text(tr("Избранное")).font(.title3.bold()).listRowSeparator(.hidden)
            }
            ForEach(results) { ItemRow(item: $0, push: push, showsPlace: true) }
            if !onPictures.isEmpty {
                Section(tr("Текст на снимках")) { ForEach(onPictures) { ItemRow(item: $0, push: push, showsPlace: true) } }
            }
        }
        .listStyle(.plain)
        .overlay {
            if results.isEmpty, onPictures.isEmpty {
                if busy { ProgressView() }
                else if let problem { ContentUnavailableView(tr("Не получилось"), systemImage: "wifi.exclamationmark", description: Text(problem)) }
                else if query.isEmpty { ContentUnavailableView(tr("Введите имя файла"), systemImage: "magnifyingglass", description: Text(tr("Здесь же будет избранное."))) }
                else { ContentUnavailableView.search(text: query) }
            }
        }
        .navigationTitle(tr("Поиск"))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $text, isPresented: $active, placement: .navigationBarDrawer(displayMode: .always), prompt: tr("Имя файла или папки"))
        .task(id: Request(text: query, revision: session.revision)) {
            busy = true
            onPictures = session.hidden.visible(session.photoText.search(query))
            do {
                if query.isEmpty {
                    results = session.hidden.visible(try await session.client.favorites())
                } else {
                    try await Task.sleep(for: .milliseconds(350))
                    results = session.hidden.visible(try await session.client.search(query))
                }
                problem = nil
            } catch {
                if error.isCancellation { return }
                results = []
                problem = error.russian
            }
            busy = false
        }
    }
}

/// Выбор папки на сервере: для переноса и для синхронизации.
struct FolderPicker: View {
    let title: String
    let action: String
    let obstacle: (String) -> String?
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            level("").navigationDestination(for: String.self) { level($0) }
        }
        .safeAreaInset(edge: .bottom) {
            let target = path.last ?? ""
            VStack(spacing: 8) {
                if let reason = obstacle(target) { Text(reason).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                Button { choose(target); dismiss() } label: { Text(action).font(.headline).frame(maxWidth: .infinity, minHeight: 30) }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                    .disabled(obstacle(target) != nil)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(.bar)
        }
    }

    private func level(_ folder: String) -> some View {
        PickerLevel(path: folder)
            .navigationTitle(folder.isEmpty ? title : RemotePath.name(folder))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { if folder.isEmpty { Button(tr("Отменить")) { dismiss() } } } }
    }
}

private struct PickerLevel: View {
    @Environment(Session.self) private var session
    @Environment(AppSettings.self) private var settings
    @State private var model: FolderModel

    init(path: String) { _model = State(initialValue: FolderModel(path: path)) }

    var body: some View {
        let all = model.sorted(.name).filter(\.isFolder)
        let folders = session.hidden.isOpen ? all : session.hidden.visible(all)
        List(folders) { item in
            NavigationLink(value: item.path) {
                HStack(spacing: 16) {
                    FolderIcon(accent: settings.accent)
                    Text(item.name).font(.body.weight(.semibold)).lineLimit(1)
                }
                .frame(minHeight: 42)
            }
        }
        .listStyle(.plain)
        .overlay {
            if folders.isEmpty {
                if !model.loaded { ProgressView() }
                else { ContentUnavailableView(model.problem ?? tr("Внутри нет папок"), systemImage: "folder") }
            }
        }
        .task { await model.load(session.client) }
    }
}
