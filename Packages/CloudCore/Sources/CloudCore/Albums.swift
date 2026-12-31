import Foundation

public struct PhotoAlbum: Sendable, Identifiable, Hashable {
    public let name: String
    public let count: Int
    /// Номер файла для обложки.
    public let cover: String?
    public var id: String { name }
}

/// Снимок с известным местом съёмки.
public struct PlacedPhoto: Sendable, Identifiable, Hashable {
    public let item: RemoteItem
    public let latitude: Double
    public let longitude: Double
    public var id: String { item.id }

    /// Сервер передаёт координаты из файла как есть. Бывают невозможные, от них карта падает, а 0 и 0 камера пишет, когда места не знает.
    static func isRealPlace(_ latitude: Double, _ longitude: Double) -> Bool {
        abs(latitude) <= 85 && abs(longitude) <= 180 && !(latitude == 0 && longitude == 0)
    }
}

extension CloudClient {
    private func albumURL(_ album: String = "", _ file: String = "") -> URL {
        let parts = ["remote.php/dav/photos", RemotePath.encode(component: account.userID), "albums"]
            + [album, file].filter { !$0.isEmpty }.map { RemotePath.encode(component: $0) }
        return url(parts.joined(separator: "/"))
    }

    private func albumEntries(_ address: URL, _ properties: String) async throws -> [MultiStatusParser.Entry] {
        let body = #"<?xml version="1.0"?><d:propfind \#(Self.namespaces)><d:prop>\#(properties)</d:prop></d:propfind>"#
        return Array(try MultiStatusParser.entries(try await send(request("PROPFIND", address, headers: ["Depth": "1"], body: body))).dropFirst())
    }

    /// Альбомы приложения «Фото» на сервере.
    public func albums() async throws -> [PhotoAlbum] {
        try await albumEntries(albumURL(), "<nc:nbItems/><nc:last-photo/>").map {
            let cover = $0.values["last-photo"] ?? ""
            return PhotoAlbum(name: $0.name, count: Int($0.values["nbItems"] ?? "") ?? 0, cover: cover.isEmpty || cover == "-1" ? nil : cover)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func photos(in album: PhotoAlbum) async throws -> [RemoteItem] {
        try await albumEntries(albumURL(album.name), """
        <d:getcontenttype/><d:getetag/><d:getcontentlength/><d:getlastmodified/><oc:fileid/><nc:has-preview/><nc:photos-collection-file-original-filename/>
        """).compactMap { entry in
            let v = entry.values
            // Без настоящего пути снимок не открыть: так бывает с чужими фото в общем альбоме.
            guard let path = v["photos-collection-file-original-filename"]?.trimmingCharacters(in: CharacterSet(charactersIn: "/")), !path.isEmpty else { return nil }
            return RemoteItem(path: path, isFolder: false, etag: ETag.normalize(v["getetag"]), fileID: v["fileid"] ?? "",
                              size: Int64(v["getcontentlength"] ?? "") ?? 0, modified: HTTPDate.parse(v["getlastmodified"] ?? "") ?? .distantPast,
                              contentType: v["getcontenttype"] ?? "", hasPreview: v["has-preview"] == "true")
        }
    }

    public func createAlbum(_ name: String) async throws { try await send(request("MKCOL", albumURL(name))) }

    public func renameAlbum(_ album: PhotoAlbum, to name: String) async throws {
        try await send(request("MOVE", albumURL(album.name), headers: ["Destination": albumURL(name).absoluteString]))
    }

    /// Сами снимки остаются в своих папках.
    public func deleteAlbum(_ album: PhotoAlbum) async throws { try await send(request("DELETE", albumURL(album.name))) }

    public func add(_ item: RemoteItem, to album: PhotoAlbum) async throws {
        do {
            try await send(request("COPY", fileURL(item.path), headers: ["Destination": albumURL(album.name, item.name).absoluteString]))
        } catch CloudError.http(409) {} // уже в альбоме
    }

    public func remove(_ item: RemoteItem, from album: PhotoAlbum) async throws {
        try await send(request("DELETE", albumURL(album.name, item.fileID + "-" + item.name)))
    }

    /// Снимки с местом съёмки. Сервер отдаёт все фото, поэтому читаем страницами и оставляем нужные.
    public func placedPhotos(in folder: String = "", page: Int = 1000, found: @Sendable ([PlacedPhoto]) async -> Void) async throws {
        let select = Self.properties.replacingOccurrences(of: "</d:prop>", with: "<nc:metadata-photos-gps/></d:prop>")
        var offset = 0, seen = Set<String>()
        while true {
            let entries = try await searchEntries(where: Self.like("getcontenttype", "image/%"), select: select, in: folder, offset: offset, limit: page)
            let new = entries.filter { seen.insert($0.href).inserted }
            await found(new.compactMap { entry in
                guard let latitude = Double(entry.values["latitude"] ?? ""), let longitude = Double(entry.values["longitude"] ?? ""),
                      PlacedPhoto.isRealPlace(latitude, longitude),
                      let item = MultiStatusParser.makeItem(entry, rootPath: davRootPath) else { return nil }
                return PlacedPhoto(item: item, latitude: latitude, longitude: longitude)
            })
            offset += entries.count
            if entries.count < page || new.isEmpty { return }
        }
    }
}
