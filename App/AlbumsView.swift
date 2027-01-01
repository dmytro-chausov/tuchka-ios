import CloudCore
import MapKit
import SwiftUI

/// Альбомы приложения «Фото» на сервере: те же, что в браузере.
struct AlbumsPage: View {
    @Environment(Session.self) private var session
    @State private var albums: [PhotoAlbum] = []
    @State private var loaded = false
    @State private var problem: String?
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16)], spacing: 22) {
                ForEach(albums) { album in
                    NavigationLink(value: album) {
                        VStack(alignment: .leading, spacing: 3) {
                            Cover(album: album)
                            Text(album.name).font(.body.weight(.semibold)).lineLimit(1).padding(.top, 5)
                            Text(plural(album.count, tr("снимок"), tr("снимка"), tr("снимков"))).font(.footnote).foregroundStyle(.secondary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(20)
        }
        .overlay {
            if albums.isEmpty {
                if !loaded { ProgressView() }
                else if let problem { ContentUnavailableView(tr("Альбомы не открылись"), systemImage: "wifi.exclamationmark", description: Text(problem)) }
                else { ContentUnavailableView(tr("Альбомов пока нет"), systemImage: "rectangle.stack", description: Text(tr("Создайте первый кнопкой с плюсом."))) }
            }
        }
        .toolbar { Button(tr("Новый альбом"), systemImage: "plus") { name = ""; naming = true } }
        .alert(tr("Новый альбом"), isPresented: $naming) {
            TextField(tr("Название"), text: $name)
            Button(tr("Создать")) {
                let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if RemotePath.isSafeName(title) { session.perform { try await $0.createAlbum(title) } }
            }
            Button(tr("Отменить"), role: .cancel) {}
        }
        .refreshable { await load() }
        .task(id: session.revision) { await load() }
    }

    private func load() async {
        do {
            albums = try await session.client.albums()
            problem = nil
        } catch CloudError.notFound {
            problem = tr("На сервере нет приложения «Фото».")
        } catch { if !error.isCancellation { problem = error.russian } }
        loaded = true
    }
}

private struct Cover: View {
    @Environment(Session.self) private var session
    let album: PhotoAlbum
    @State private var image: UIImage?

    var body: some View {
        Color(uiColor: .secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(systemName: "photo.on.rectangle").font(.largeTitle).foregroundStyle(.tertiary) }
            }
            .clipShape(.rect(cornerRadius: 18))
            .task(id: album.cover) {
                guard let cover = album.cover else { return image = nil }
                image = await Thumbnails.shared.image(for: RemoteItem(path: album.name, isFolder: false, fileID: cover, hasPreview: true), client: session.client)
            }
    }
}

struct AlbumView: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let album: PhotoAlbum
    @State private var items: [RemoteItem] = []
    @State private var loaded = false
    @State private var problem: String?
    @State private var renaming = false
    @State private var name = ""
    @State private var deleting = false

    var body: some View {
        let shown = session.hidden.visible(items)
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2) {
                ForEach(shown) { item in
                    Button { session.opener.open(item, among: shown) } label: { PhotoCell(item: item) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(tr("Отправить файл"), systemImage: "square.and.arrow.up") { session.opener.send([item]) }
                            Button(tr("Убрать из альбома"), systemImage: "minus.circle") { session.perform { try await $0.remove(item, from: album) } }
                        }
                }
            }
        }
        .overlay {
            if shown.isEmpty {
                if !loaded { ProgressView() }
                else { ContentUnavailableView(problem ?? tr("В альбоме пусто"), systemImage: "photo", description: Text(problem == nil ? tr("Долгое нажатие на снимок в ленте добавит его сюда.") : "")) }
            }
        }
        .navigationTitle(album.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu(tr("Действия"), systemImage: "ellipsis") {
                Button(tr("Переименовать"), systemImage: "pencil") { name = album.name; renaming = true }
                Button(tr("Удалить альбом"), systemImage: "trash", role: .destructive) { deleting = true }
            }
        }
        .alert(tr("Название альбома"), isPresented: $renaming) {
            TextField(tr("Название"), text: $name)
            Button(tr("Сохранить")) {
                let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard title != album.name, RemotePath.isSafeName(title) else { return }
                session.perform { try await $0.renameAlbum(album, to: title) }
                dismiss()
            }
            Button(tr("Отменить"), role: .cancel) {}
        }
        .confirmationDialog(tr("Удалить альбом «\(album.name)»?"), isPresented: $deleting, titleVisibility: .visible) {
            Button(tr("Удалить"), role: .destructive) { session.perform { try await $0.deleteAlbum(album) }; dismiss() }
            Button(tr("Отменить"), role: .cancel) {}
        } message: { Text(tr("Сами снимки останутся в своих папках.")) }
        .task(id: session.revision) {
            do {
                items = try await session.client.photos(in: album)
                problem = nil
            } catch { if !error.isCancellation { problem = error.russian } }
            loaded = true
        }
    }
}

/// В какой альбом положить снимок.
struct AlbumChooser: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let item: RemoteItem
    @State private var albums: [PhotoAlbum]?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List(albums ?? []) { album in
                Button {
                    session.perform { [item] in try await $0.add(item, to: album) }
                    dismiss()
                } label: { LabeledContent(album.name, value: album.count.formatted()).foregroundStyle(.primary) }
            }
            .overlay {
                if let problem { ContentUnavailableView(problem, systemImage: "wifi.exclamationmark") }
                else if albums == nil { ProgressView() }
                else if albums?.isEmpty == true { ContentUnavailableView(tr("Альбомов пока нет"), systemImage: "rectangle.stack", description: Text(tr("Создайте альбом на вкладке «Фото»."))) }
            }
            .navigationTitle(tr("Добавить в альбом"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(tr("Отменить")) { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
        .task { do { albums = try await session.client.albums() } catch { problem = error.russian } }
    }
}

/// Снимки на карте по месту съёмки.
struct PhotoMap: View {
    @Environment(Session.self) private var session
    let folders: [String]
    @State private var photos: [PlacedPhoto] = []
    @State private var loaded = false
    @State private var problem: String?
    @State private var span = MKCoordinateSpan(latitudeDelta: 60, longitudeDelta: 60)
    @State private var region: MKCoordinateRegion?
    /// Масштаб задаём сами: автоматический менялся бы вслед за метками, а метки вслед за ним, без конца.
    @State private var camera: MapCameraPosition = .region(MKCoordinateRegion(center: .init(latitude: 30, longitude: 10), span: .init(latitudeDelta: 100, longitudeDelta: 160)))
    @State private var group: Group?

    fileprivate struct Group: Identifiable {
        let id: String
        var photos: [PlacedPhoto]
        var place: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: photos[0].latitude, longitude: photos[0].longitude) }
    }

    /// Соседние снимки собираем в одну метку: клетка сетки зависит от масштаба. Рисуем только то, что на экране.
    private var groups: [Group] {
        let cell = max(span.longitudeDelta / 6, 0.0002)
        var found: [String: Group] = [:]
        for photo in photos where session.hidden.visible([photo.item]).count == 1 {
            if let region {
                guard abs(photo.latitude - region.center.latitude) < region.span.latitudeDelta else { continue }
                let distance = abs(photo.longitude - region.center.longitude)
                guard min(distance, 360 - distance) < region.span.longitudeDelta else { continue }
            }
            let key = "\(Int((photo.latitude / cell).rounded(.down)))/\(Int((photo.longitude / cell).rounded(.down)))"
            found[key, default: Group(id: key, photos: [])].photos.append(photo)
        }
        return Array(found.values)
    }

    var body: some View {
        Map(position: $camera) {
            ForEach(groups) { group in
                Annotation("", coordinate: group.place) {
                    Button { if group.photos.count == 1 { session.opener.open(group.photos[0].item) } else { self.group = group } } label: { Pin(group: group, client: session.client) }
                        .buttonStyle(.plain)
                }
            }
        }
        .onMapCameraChange(frequency: .onEnd) { change in
            guard change.region.span.longitudeDelta.isFinite, change.region.center.latitude.isFinite else { return }
            span = change.region.span
            region = change.region
        }
        .overlay {
            if photos.isEmpty {
                if let problem { ContentUnavailableView(tr("Карта не загрузилась"), systemImage: "wifi.exclamationmark", description: Text(problem)).background(.regularMaterial) }
                else if loaded {
                    ContentUnavailableView(tr("Нет снимков с местом"), systemImage: "map", description: Text(tr("Сервер узнаёт место из самого фото и может сделать это не сразу.")))
                        .background(.regularMaterial)
                } else { ProgressView().controlSize(.large) }
            }
        }
        .sheet(item: $group) { group in
            NavigationStack {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 2)], spacing: 2) {
                        ForEach(group.photos) { photo in
                            Button {
                                self.group = nil
                                // Просмотр откроется, когда этот лист уйдёт с экрана.
                                Task { try? await Task.sleep(for: .milliseconds(600)); session.opener.open(photo.item, among: group.photos.map(\.item)) }
                            } label: { PhotoCell(item: photo.item) }.buttonStyle(.plain)
                        }
                    }
                }
                .navigationTitle(plural(group.photos.count, tr("снимок"), tr("снимка"), tr("снимков")))
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
        .task(id: folders) {
            photos = []
            loaded = false
            problem = nil
            do {
                for folder in MediaFeed.outermost(folders) {
                    do {
                        try await session.client.placedPhotos(in: folder) { new in
                            await MainActor.run {
                                // Дальше карту двигает человек.
                                if photos.isEmpty, let around = Self.around(new) { camera = .region(around) }
                                photos += new
                            }
                        }
                    } catch CloudError.notFound where !folder.isEmpty {}
                }
                loaded = true
            } catch { if !error.isCancellation { problem = error.russian } }
        }
    }

    /// Область, куда попадают все снимки.
    private static func around(_ photos: [PlacedPhoto]) -> MKCoordinateRegion? {
        let latitudes = photos.map(\.latitude), longitudes = photos.map(\.longitude)
        guard let south = latitudes.min(), let north = latitudes.max(), let west = longitudes.min(), let east = longitudes.max() else { return nil }
        let center = CLLocationCoordinate2D(latitude: (south + north) / 2, longitude: (west + east) / 2)
        let height = min(max((north - south) * 1.4, 0.02), 2 * (89 - abs(center.latitude)))
        return MKCoordinateRegion(center: center, span: .init(latitudeDelta: height, longitudeDelta: min(max((east - west) * 1.4, 0.02), 340)))
    }

    private struct Pin: View {
        // Не через окружение: карта измеряет метки ещё до того, как передаст его, и приложение падало.
        let group: Group
        let client: CloudClient
        @State private var image: UIImage?

        var body: some View {
            RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground))
                .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
                .frame(width: 52, height: 52)
                .clipShape(.rect(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).stroke(.white, lineWidth: 3) }
                .overlay(alignment: .topTrailing) {
                    if group.photos.count > 1 {
                        Text(group.photos.count.formatted()).font(.caption2.bold()).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2).background(.tint, in: .capsule).offset(x: 8, y: -8)
                    }
                }
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                .accessibilityLabel(plural(group.photos.count, tr("снимок"), tr("снимка"), tr("снимков")))
                .task(id: group.photos[0].id) { image = await Thumbnails.shared.image(for: group.photos[0].item, client: client) }
        }
    }
}
