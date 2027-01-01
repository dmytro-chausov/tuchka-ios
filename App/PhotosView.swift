import CloudCore
import SwiftUI

struct PhotosTab: View {
    @Environment(Session.self) private var session
    @Environment(PhotoUploader.self) private var uploader
    @Environment(AppSettings.self) private var settings
    @State private var items: [RemoteItem] = []
    @State private var feed: MediaFeed?
    @State private var past: [RemoteItem] = []
    @State private var choosingFolders = false
    @State private var complete = false
    @State private var busy = false
    @State private var problem: String?
    @State private var settingsOpen = false
    @State private var page: Page = .timeline
    @State private var choosingAlbum: RemoteItem?

    enum Page: String, CaseIterable, Identifiable {
        case timeline = "Лента", albums = "Альбомы", map = "Карта"
        var id: Self { self }
    }

    private var folders: [String] { settings.photoFolders[session.account.id] ?? [] }

    private struct Month: Identifiable { let id: Date; var items: [RemoteItem] }

    private var months: [Month] {
        var result: [Month] = []
        for item in session.hidden.visible(items) {
            let start = Calendar.current.dateInterval(of: .month, for: item.modified)?.start ?? item.modified
            if result.last?.id == start { result[result.count - 1].items.append(item) } else { result.append(Month(id: start, items: [item])) }
        }
        return result
    }

    var body: some View {
        NavigationStack {
            Group {
                switch page {
                case .timeline: timeline
                case .albums: AlbumsPage()
                case .map: PhotoMap(folders: folders)
                }
            }
            .safeAreaInset(edge: .top) {
                Picker(tr("Вид"), selection: $page) { ForEach(Page.allCases) { Text(tr(key: $0.rawValue)).tag($0) } }
                    .pickerStyle(.segmented).padding(.horizontal, 20).padding(.vertical, 8).background(.bar)
            }
            .navigationTitle(tr("Фото"))
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: PhotoAlbum.self) { AlbumView(album: $0) }
            .toolbar {
                if page != .albums {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(tr("Папки"), systemImage: folders.isEmpty ? "folder" : "folder.fill") { choosingFolders = true }
                    }
                }
            }
        }
        .sheet(isPresented: $choosingFolders) { PhotoFolders() }
        .sheet(item: $choosingAlbum) { AlbumChooser(item: $0) }
    }

    private var timeline: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Button { settingsOpen = true } label: { UploadStatusRow() }
                        .buttonStyle(.plain).padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 18)
                    OnThisDay(items: session.hidden.visible(past))
                    ForEach(months) { month in
                        Text(month.id.formatted(.dateTime.month(.wide).year()).capitalizedFirst)
                            .font(.title3.bold()).padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 10)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2) {
                            ForEach(month.items) { item in
                                Button { session.opener.open(item, among: session.hidden.visible(items)) } label: { PhotoCell(item: item) }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button(tr("Отправить файл"), systemImage: "square.and.arrow.up") { session.opener.send([item]) }
                                        if item.canShare { Button(tr("Ссылка на сервер"), systemImage: "link") { session.shareLink(for: item) } }
                                        Button(tr("Добавить в альбом"), systemImage: "rectangle.stack.badge.plus") { choosingAlbum = item }
                                        Button(tr("Доступ и версии"), systemImage: "person.2") { session.details = .init(item: item, page: .access) }
                                    }
                            }
                        }
                    }
                    if !complete, !items.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding(24).onAppear { Task { await more() } }.id(items.count)
                    }
                }
            }
            .overlay {
                if items.isEmpty {
                    if let problem { ContentUnavailableView(tr("Фото не загрузились"), systemImage: "wifi.exclamationmark", description: Text(problem)) }
                    else if complete { ContentUnavailableView(tr("Пока нет фото"), systemImage: "photo.on.rectangle", description: Text(folders.isEmpty ? tr("Здесь появятся все фото и видео с сервера.") : tr("В выбранных папках нет фото и видео."))) }
                    else { ProgressView() }
                }
            }
            .refreshable { await reload() }
            .task(id: session.revision) { await reload() }
            .onChange(of: folders) {
                items = []
                complete = false
                Task { await reload() }
            }
            .onChange(of: uploader.isRunning) { _, running in if !running, uploader.isEnabled { Task { await reload() } } }
            .sheet(isPresented: $settingsOpen) {
                NavigationStack {
                    PhotoUploadSettings().toolbar { ToolbarItem(placement: .confirmationAction) { Button(tr("Готово")) { settingsOpen = false } } }
                }
            }
    }

    private func reload() async {
        // Прежняя лента остаётся на экране, пока не придёт новая.
        do {
            let asked = folders
            let fresh = MediaFeed(client: session.client, folders: asked)
            let page = try await fresh.next()
            // Пока ждали, могли выбрать другие папки.
            guard asked == folders else { return }
            feed = fresh
            items = page
            complete = page.count < 200
            problem = nil
            var found: [RemoteItem] = []
            for folder in MediaFeed.outermost(asked) { found += (try? await session.client.onThisDay(in: folder)) ?? [] }
            if asked == folders { past = found.sorted { $0.modified > $1.modified } }
        } catch {
            if !error.isCancellation { problem = error.russian }
        }
    }

    private func more() async {
        guard !busy, !complete, let feed else { return }
        busy = true
        defer { busy = false }
        guard let page = try? await feed.next(), feed === self.feed else { return }
        let known = Set(items.map(\.id))
        let new = page.filter { !known.contains($0.id) }
        items += new
        complete = page.count < 200
    }
}

/// Снимки этого же числа в прошлые годы.
private struct OnThisDay: View {
    @Environment(Session.self) private var session
    let items: [RemoteItem]

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(tr("В этот день")).font(.title3.bold()).padding(.horizontal, 20)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(items) { item in
                            Button { session.opener.open(item, among: items) } label: {
                                PhotoCell(item: item).frame(width: 130, height: 130).clipShape(.rect(cornerRadius: 14))
                                    .overlay(alignment: .bottomLeading) {
                                        Text(item.modified.formatted(.dateTime.year())).font(.footnote.bold()).foregroundStyle(.white).shadow(radius: 3).padding(8)
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .scrollIndicators(.hidden).frame(height: 130)
            }
            .padding(.bottom, 14)
        }
    }
}

struct PhotoCell: View {
    @Environment(Session.self) private var session
    let item: RemoteItem
    @State private var image: UIImage?

    var body: some View {
        Color(uiColor: .secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(systemName: FileKind(name: item.name, type: item.contentType).symbol).foregroundStyle(.tertiary) }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if item.contentType.hasPrefix("video/") {
                    Image(systemName: "play.fill").font(.caption).foregroundStyle(.white).shadow(radius: 3).padding(7)
                }
            }
            .contentShape(.rect)
            .accessibilityLabel(item.name)
            .task(id: item.id + item.etag) {
                image = await Thumbnails.shared.image(for: item, client: session.client)
            }
    }
}

struct UploadStatusRow: View {
    @Environment(PhotoUploader.self) private var uploader

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if uploader.isRunning, uploader.remaining > 0 { ProgressRing(value: uploader.progress).frame(width: 30, height: 30) }
                else { Image(systemName: symbol).font(.title2).foregroundStyle(uploader.isEnabled && uploader.problem == nil ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary)) }
            }
            .frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 20))
        .contentShape(.rect)
    }

    private var symbol: String {
        if !uploader.isEnabled { return "icloud.and.arrow.up" }
        return uploader.problem == nil ? "checkmark.circle.fill" : "exclamationmark.circle"
    }

    private var title: String {
        if !uploader.isEnabled { return tr("Включить автозагрузку") }
        if uploader.isRunning, uploader.remaining > 0 { return tr("Отправляю \(uploader.total - uploader.remaining + 1) из \(uploader.total)") }
        return uploader.problem == nil ? tr("Всё на сервере") : tr("Автозагрузка ждёт")
    }

    private var detail: String {
        if !uploader.isEnabled { return tr("Новые фото с iPhone сами попадут на сервер") }
        if uploader.isRunning, let name = uploader.currentName { return name }
        if let problem = uploader.problem { return problem }
        return tr("Отправлено: \(uploader.uploadedCount.formatted())")
    }
}

struct PhotoUploadSettings: View {
    @Environment(PhotoUploader.self) private var uploader
    @Environment(AppSettings.self) private var settings
    @State private var choosing = false
    @State private var choosingFolder = false

    var body: some View {
        @Bindable var uploader = uploader
        @Bindable var settings = settings
        Form {
            Section {
                Toggle(tr("Автозагрузка"), isOn: Binding(get: { uploader.isEnabled }, set: { if $0 { choosing = true } else { uploader.disable() } }))
                    .confirmationDialog(tr("Что отправлять?"), isPresented: $choosing, titleVisibility: .visible) {
                        Button(tr("Только новые")) { Task { await uploader.enable(everything: false) } }
                        Button(tr("Все фото с iPhone")) { Task { await uploader.enable(everything: true) } }
                        Button(tr("Отменить"), role: .cancel) {}
                    }
                if uploader.isEnabled {
                    Toggle(tr("Вместе с видео"), isOn: $uploader.includesVideos)
                }
            } footer: {
                Text(tr("Фото с iPhone сами по себе не удаляются."))
            }
            Section {
                Button { choosingFolder = true } label: {
                    LabeledContent(tr("Папка на сервере")) { Text(uploader.options.remoteFolder.isEmpty ? tr("Файлы") : uploader.options.remoteFolder) }
                }
                .foregroundStyle(.primary)
                Picker(tr("Внутри неё"), selection: $uploader.options.layout) {
                    ForEach(PhotoOptions.Layout.allCases) { Text($0.title).tag($0) }
                }
                NavigationLink { AlbumPicker() } label: {
                    LabeledContent(tr("Альбомы"), value: uploader.options.albumIDs.isEmpty ? tr("Все фото") : uploader.options.albumIDs.count.formatted())
                }
            } header: { Text(tr("Откуда и куда")) } footer: { Text(tr("Уже отправленные снимки останутся на прежнем месте.")) }
            if let problem = uploader.problem {
                Section {
                    Text(problem)
                    if uploader.authorization == .denied || uploader.authorization == .restricted {
                        Button(tr("Открыть настройки iPhone")) {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                }
            }
            if uploader.isEnabled {
                Section {
                    LabeledContent(tr("Отправлено"), value: uploader.uploadedCount.formatted())
                    if let date = uploader.lastFinished { LabeledContent(tr("Последняя проверка"), value: date.formatted(.relative(presentation: .named))) }
                    Button(tr("Проверить сейчас")) { uploader.start(manually: true) }.disabled(uploader.isRunning)
                    if uploader.hasSkipped { Button(tr("Отправить и старые фото")) { uploader.uploadSkipped() } }
                }
            }
            Section {
                Toggle(tr("Имена по дате съёмки"), isOn: $uploader.options.namesByDate)
                if uploader.options.namesByDate {
                    LabeledContent(tr("Маска")) {
                        TextField(PhotoOptions.defaultMask, text: $uploader.options.mask)
                            .multilineTextAlignment(.trailing).textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                }
            } header: { Text(tr("Дополнительно")) } footer: {
                Text(uploader.options.namesByDate
                     ? tr("Получится: \(uploader.options.baseName(original: "IMG_5126", date: .now)).jpg\nyy год, MM месяц, dd день, HH часы, mm минуты, ss секунды. Четыре цифры в конце добавляются всегда.")
                     : tr("Сейчас файлы называются как в камере, например IMG_5126.HEIC."))
            }
            Section {
                Toggle(tr("Наибольшая совместимость"), isOn: $uploader.options.convertsToJPEG)
            } footer: { Text(tr("Фото HEIC отправляются в формате JPEG. На iPhone они не меняются.")) }
            Section {
                Toggle("Live Photo", isOn: $uploader.options.livePhotos)
            } footer: { Text(tr("Вместе со снимком отправляется его видео. Если выключить, отправится только фото.")) }
            Section {
                Toggle(tr("Удалять с iPhone после загрузки"), isOn: $uploader.options.deletesUploaded)
            } footer: {
                Text(tr("После загрузки iPhone спросит, удалить ли отправленные снимки. Они ещё 30 дней лежат в «Недавно удалённых». Если включены Фото iCloud, снимки исчезнут и там."))
            }
            Section {
                Toggle(tr("Только по Wi‑Fi"), isOn: $settings.wifiOnly)
            } footer: {
                Text(tr("Действует и на папки. Пока приложение закрыто, iOS сама решает, когда дать ему поработать, обычно несколько раз в день. Чтобы всё ушло сразу, откройте приложение."))
            }
        }
        .sheet(isPresented: $choosingFolder) {
            FolderPicker(title: tr("Куда отправлять фото"), action: tr("Выбрать эту папку"), obstacle: { _ in nil }) { uploader.options.folder = $0 }
        }
        .navigationTitle(tr("Автозагрузка"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Из каких папок сервера собирать вкладку «Фото».
private struct PhotoFolders: View {
    @Environment(Session.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false

    var body: some View {
        let folders = settings.photoFolders[session.account.id] ?? []
        NavigationStack {
            List {
                Section {
                    ForEach(folders, id: \.self) { folder in
                        HStack(spacing: 16) {
                            FolderIcon(accent: settings.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(RemotePath.name(folder)).font(.body.weight(.semibold))
                                if !RemotePath.parent(folder).isEmpty { Text(RemotePath.parent(folder)).font(.footnote).foregroundStyle(.secondary) }
                            }
                            .lineLimit(1)
                            Spacer(minLength: 8)
                            Button(tr("Убрать"), systemImage: "minus.circle") { set(folders.filter { $0 != folder }) }
                                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                    }
                    Button(tr("Добавить папку"), systemImage: "plus") { adding = true }
                } footer: {
                    Text(folders.isEmpty
                         ? tr("Сейчас видны фото и видео со всего облака. Добавьте папки, и лента с картой покажут только их.")
                         : tr("Лента и карта показывают фото и видео из этих папок и всего, что внутри них."))
                }
                if !folders.isEmpty { Section { Button(tr("Показывать всё облако")) { set([]) } } }
            }
            .navigationTitle(tr("Папки с фото"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(tr("Готово")) { dismiss() } } }
            .sheet(isPresented: $adding) {
                FolderPicker(title: tr("Папка с фото"), action: tr("Добавить эту папку"), obstacle: { folder in
                    if folder.isEmpty { return tr("Откройте нужную папку.") }
                    return folders.contains(folder) ? tr("Эта папка уже выбрана.") : nil
                }) { set(folders + [$0]) }
            }
        }
    }

    private func set(_ folders: [String]) { settings.photoFolders[session.account.id] = folders.isEmpty ? nil : folders }
}

/// Какие альбомы iPhone отправлять. Ничего не выбрано — значит всё.
private struct AlbumPicker: View {
    @Environment(PhotoUploader.self) private var uploader
    @State private var albums: [PhotoUploader.Album] = []

    var body: some View {
        List {
            Section {
                row(tr("Все фото"), count: nil, on: uploader.options.albumIDs.isEmpty) { uploader.setAlbums([]) }
            }
            Section {
                ForEach(albums) { album in
                    let chosen = uploader.options.albumIDs.contains(album.id)
                    row(album.title, count: album.count, on: chosen) {
                        uploader.setAlbums(chosen ? uploader.options.albumIDs.filter { $0 != album.id } : uploader.options.albumIDs + [album.id])
                    }
                }
            } footer: { if albums.isEmpty { Text(tr("Альбомы появятся, когда вы включите автозагрузку и разрешите доступ к фото.")) } }
        }
        .navigationTitle(tr("Альбомы"))
        .task { albums = uploader.albums() }
    }

    private func row(_ title: String, count: Int?, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                if let count { Text(count.formatted()).foregroundStyle(.secondary) }
                Image(systemName: "checkmark").foregroundStyle(.tint).opacity(on ? 1 : 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
