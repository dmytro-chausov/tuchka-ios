import Foundation

/// Общая лента фото и видео из нескольких папок, новые сверху. Сервер ищет только в одной папке за раз, поэтому ответы соединяем сами.
public actor MediaFeed {
    private struct Source {
        let folder: String
        var offset = 0
        var waiting: ArraySlice<RemoteItem> = []
        var complete = false
    }

    private let client: CloudClient
    private var sources: [Source]
    private var seen = Set<String>()

    /// - Parameter folders: пусто — всё облако.
    public init(client: CloudClient, folders: [String]) {
        self.client = client
        sources = Self.outermost(folders).map { Source(folder: $0) }
    }

    /// Без папок, которые уже лежат внутри других выбранных.
    public static func outermost(_ folders: [String]) -> [String] {
        let all = Set(folders)
        guard !all.isEmpty, !all.contains("") else { return [""] }
        return all.filter { folder in !all.contains { folder.hasPrefix($0 + "/") } }.sorted()
    }

    /// Следующие снимки; меньше, чем просили, — лента кончилась.
    public func next(_ count: Int = 200) async throws -> [RemoteItem] {
        let before = (sources, seen)
        do { return try await collect(count) } catch {
            // Связь пропала на полпути: в следующий раз начнём с того же места.
            (sources, seen) = before
            throw error
        }
    }

    private func collect(_ count: Int) async throws -> [RemoteItem] {
        var result: [RemoteItem] = []
        while result.count < count {
            for index in sources.indices where sources[index].waiting.isEmpty && !sources[index].complete { try await fill(index, count) }
            guard let newest = sources.indices.filter({ !sources[$0].waiting.isEmpty })
                .max(by: { sources[$0].waiting.first!.modified < sources[$1].waiting.first!.modified }) else { break }
            result.append(sources[newest].waiting.removeFirst())
        }
        return result
    }

    private func fill(_ index: Int, _ limit: Int) async throws {
        let page: [RemoteItem]
        do {
            page = try await client.media(in: sources[index].folder, offset: sources[index].offset, limit: limit)
        } catch CloudError.notFound where !sources[index].folder.isEmpty {
            // Папку удалили или переименовали: остальные показываем.
            sources[index].complete = true
            return
        }
        let new = page.filter { seen.insert($0.id).inserted }
        sources[index].offset += page.count
        sources[index].waiting = new[...]
        sources[index].complete = page.count < limit || new.isEmpty
    }
}
