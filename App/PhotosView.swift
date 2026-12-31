import CloudCore
import SwiftUI

struct PhotosTab: View {
    @Environment(Session.self) private var session
    @Environment(PhotoUploader.self) private var uploader
    @State private var items: [RemoteItem] = []
    @State private var offset = 0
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
                case .map: PhotoMap()
                }
            }
            .safeAreaInset(edge: .top) {
                Picker("Вид", selection: $page) { ForEach(Page.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).padding(.horizontal, 20).padding(.vertical, 8).background(.bar)
            }
            .navigationTitle("Фото")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: PhotoAlbum.self) { AlbumView(album: $0) }
        }
        .sheet(item: $choosingAlbum) { AlbumChooser(item: $0) }
    }

    private var timeline: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Button { settingsOpen = true } label: { UploadStatusRow() }
                        .buttonStyle(.plain).padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 18)
                    ForEach(months) { month in
                        Text(month.id.formatted(.dateTime.month(.wide).year()).capitalizedFirst)
                            .font(.title3.bold()).padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 10)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2) {
                            ForEach(month.items) { item in
                                Button { session.opener.open(item) } label: { PhotoCell(item: item) }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Отправить файл", systemImage: "square.and.arrow.up") { session.opener.send([item]) }
                                        if item.canShare { Button("Ссылка на сервер", systemImage: "link") { session.shareLink(for: item) } }
                                        Button("Добавить в альбом", systemImage: "rectangle.stack.badge.plus") { choosingAlbum = item }
                                        Button("Доступ и версии", systemImage: "person.2") { session.details = .init(item: item, page: .access) }
                                    }
                            }
                        }
                    }
                    if !complete, !items.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding(24).onAppear { Task { await more() } }.id(offset)
                    }
                }
            }
            .overlay {
                if items.isEmpty {
                    if let problem { ContentUnavailableView("Фото не загрузились", systemImage: "wifi.exclamationmark", description: Text(problem)) }
                    else if complete { ContentUnavailableView("Пока нет фото", systemImage: "photo.on.rectangle", description: Text("Здесь появятся все фото и видео с сервера.")) }
                    else { ProgressView() }
                }
            }
            .refreshable { await reload() }
            .task(id: session.revision) { await reload() }
            .onChange(of: uploader.isRunning) { _, running in if !running, uploader.isEnabled { Task { await reload() } } }
            .sheet(isPresented: $settingsOpen) {
                NavigationStack {
                    PhotoUploadSettings().toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { settingsOpen = false } } }
                }
            }
    }

    private func reload() async {
        // Прежняя лента остаётся на экране, пока не придёт новая.
        do {
            let page = try await session.client.media(offset: 0, limit: 200)
            items = page
            offset = page.count
            complete = page.count < 200
            problem = nil
        } catch {
            if !error.isCancellation { problem = error.russian }
        }
    }

    private func more() async {
        guard !busy, !complete else { return }
        busy = true
        defer { busy = false }
        guard let page = try? await session.client.media(offset: offset, limit: 200) else { return }
        let known = Set(items.map(\.id))
        let new = page.filter { !known.contains($0.id) }
        items += new
        offset += page.count
        complete = page.count < 200 || new.isEmpty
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
        if !uploader.isEnabled { return "Включить автозагрузку" }
        if uploader.isRunning, uploader.remaining > 0 { return "Отправляю, осталось \(uploader.remaining.formatted())" }
        return uploader.problem == nil ? "Всё на сервере" : "Автозагрузка ждёт"
    }

    private var detail: String {
        if !uploader.isEnabled { return "Новые фото с iPhone сами попадут на сервер" }
        if uploader.isRunning, let name = uploader.currentName { return name }
        if let problem = uploader.problem { return problem }
        return "Отправлено: \(uploader.uploadedCount.formatted())"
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
                Toggle("Автозагрузка", isOn: Binding(get: { uploader.isEnabled }, set: { if $0 { choosing = true } else { uploader.disable() } }))
                    .confirmationDialog("Что отправлять?", isPresented: $choosing, titleVisibility: .visible) {
                        Button("Только новые") { Task { await uploader.enable(everything: false) } }
                        Button("Все фото с iPhone") { Task { await uploader.enable(everything: true) } }
                        Button("Отменить", role: .cancel) {}
                    }
                if uploader.isEnabled {
                    Toggle("Вместе с видео", isOn: $uploader.includesVideos)
                }
            } footer: {
                Text("Фото с iPhone сами по себе не удаляются.")
            }
            Section {
                Button { choosingFolder = true } label: {
                    LabeledContent("Папка на сервере") { Text(uploader.options.remoteFolder.isEmpty ? "Файлы" : uploader.options.remoteFolder) }
                }
                .foregroundStyle(.primary)
                Picker("Внутри неё", selection: $uploader.options.layout) {
                    ForEach(PhotoOptions.Layout.allCases) { Text($0.title).tag($0) }
                }
                NavigationLink { AlbumPicker() } label: {
                    LabeledContent("Альбомы", value: uploader.options.albumIDs.isEmpty ? "Все фото" : uploader.options.albumIDs.count.formatted())
                }
            } header: { Text("Откуда и куда") } footer: { Text("Уже отправленные снимки останутся на прежнем месте.") }
            if let problem = uploader.problem {
                Section {
                    Text(problem)
                    if uploader.authorization == .denied || uploader.authorization == .restricted {
                        Button("Открыть настройки iPhone") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                }
            }
            if uploader.isEnabled {
                Section {
                    LabeledContent("Отправлено", value: uploader.uploadedCount.formatted())
                    if let date = uploader.lastFinished { LabeledContent("Последняя проверка", value: date.formatted(.relative(presentation: .named))) }
                    Button("Проверить сейчас") { uploader.start(manually: true) }.disabled(uploader.isRunning)
                    if uploader.hasSkipped { Button("Отправить и старые фото") { uploader.uploadSkipped() } }
                }
            }
            Section {
                Toggle("Имена по дате съёмки", isOn: $uploader.options.namesByDate)
                if uploader.options.namesByDate {
                    LabeledContent("Маска") {
                        TextField(PhotoOptions.defaultMask, text: $uploader.options.mask)
                            .multilineTextAlignment(.trailing).textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                }
            } header: { Text("Дополнительно") } footer: {
                Text(uploader.options.namesByDate
                     ? "Получится: \(uploader.options.baseName(original: "IMG_5126", date: .now)).jpg\nyy год, MM месяц, dd день, HH часы, mm минуты, ss секунды. Четыре цифры в конце добавляются всегда."
                     : "Сейчас файлы называются как в камере, например IMG_5126.HEIC.")
            }
            Section {
                Toggle("Наибольшая совместимость", isOn: $uploader.options.convertsToJPEG)
            } footer: { Text("Фото HEIC отправляются в формате JPEG. На iPhone они не меняются.") }
            Section {
                Toggle("Live Photo", isOn: $uploader.options.livePhotos)
            } footer: { Text("Вместе со снимком отправляется его видео. Если выключить, отправится только фото.") }
            Section {
                Toggle("Удалять с iPhone после загрузки", isOn: $uploader.options.deletesUploaded)
            } footer: {
                Text("После загрузки iPhone спросит, удалить ли отправленные снимки. Они ещё 30 дней лежат в «Недавно удалённых». Если включены Фото iCloud, снимки исчезнут и там.")
            }
            Section {
                Toggle("Только по Wi‑Fi", isOn: $settings.wifiOnly)
            } footer: {
                Text("Действует и на папки. Пока приложение закрыто, iOS сама решает, когда дать ему поработать, обычно несколько раз в день. Чтобы всё ушло сразу, откройте приложение.")
            }
        }
        .sheet(isPresented: $choosingFolder) {
            FolderPicker(title: "Куда отправлять фото", action: "Выбрать эту папку", obstacle: { _ in nil }) { uploader.options.folder = $0 }
        }
        .navigationTitle("Автозагрузка")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Какие альбомы iPhone отправлять. Ничего не выбрано — значит всё.
private struct AlbumPicker: View {
    @Environment(PhotoUploader.self) private var uploader
    @State private var albums: [PhotoUploader.Album] = []

    var body: some View {
        List {
            Section {
                row("Все фото", count: nil, on: uploader.options.albumIDs.isEmpty) { uploader.setAlbums([]) }
            }
            Section {
                ForEach(albums) { album in
                    let chosen = uploader.options.albumIDs.contains(album.id)
                    row(album.title, count: album.count, on: chosen) {
                        uploader.setAlbums(chosen ? uploader.options.albumIDs.filter { $0 != album.id } : uploader.options.albumIDs + [album.id])
                    }
                }
            } footer: { if albums.isEmpty { Text("Альбомы появятся, когда вы включите автозагрузку и разрешите доступ к фото.") } }
        }
        .navigationTitle("Альбомы")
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
