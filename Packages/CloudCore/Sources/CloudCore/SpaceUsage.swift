import Foundation

/// Одинаковые файлы, лежащие в разных местах.
public struct Copies: Sendable, Identifiable {
    /// Самый старый первым.
    public let files: [RemoteItem]
    public var id: String { files[0].id }
    /// Сколько освободится, если оставить один.
    public var extra: Int64 { files[0].size * Int64(files.count - 1) }
}

extension CloudClient {
    private static let anyFile = "<d:not><d:is-collection/></d:not>"

    /// Самые большие файлы.
    public func largest(limit: Int = 100) async throws -> [RemoteItem] {
        try await search(where: Self.anyFile, select: Self.properties, order: "<oc:size/>", offset: 0, limit: limit)
    }

    /// Ищет копии. Сначала сравнивает размеры, потом начало, середину и конец; файлы до 192 КБ целиком.
    public func copies(from smallest: Int64 = 100_000, page: Int = 1000, progress: ProgressHandler? = nil) async throws -> [Copies] {
        var sizes: [Int64: [RemoteItem]] = [:], seen = Set<String>(), offset = 0
        // Сверху большие, поэтому на первом мелком можно остановиться.
        while true {
            let found = try await search(where: Self.anyFile, select: Self.properties, order: "<oc:size/>", offset: offset, limit: page)
            let new = found.filter { seen.insert($0.id).inserted }
            for item in new where item.size >= smallest { sizes[item.size, default: []].append(item) }
            offset += found.count
            if found.count < page || new.isEmpty || found.last!.size < smallest { break }
        }
        let suspects = sizes.values.filter { $0.count > 1 }.flatMap { $0 }
        var same: [Data: [RemoteItem]] = [:]
        try await withThrowingTaskGroup(of: (RemoteItem, Data?).self) { group in
            var queue = suspects.makeIterator(), done = 0
            func add() { if let item = queue.next() { group.addTask { (item, try await self.sample(item)) } } }
            for _ in 0..<4 { add() }
            while let (item, sample) = try await group.next() {
                if let sample { same[sample, default: []].append(item) }
                done += 1
                progress?(Double(done) / Double(suspects.count))
                add()
            }
        }
        return same.values.filter { $0.count > 1 }
            .map { Copies(files: $0.sorted { ($0.modified, $0.path) < ($1.modified, $1.path) }) }
            .sorted { $0.extra > $1.extra }
    }

    /// Размер и три куска файла; nil — файл не читается, судить о нём нельзя.
    private func sample(_ item: RemoteItem) async throws -> Data? {
        let piece: Int64 = 65_536
        var result = Data("\(item.size)/".utf8)
        let starts = item.size <= piece * 3 ? [] : [0, item.size / 2, item.size - piece]
        do {
            if starts.isEmpty { return result + (try await read(item.path, 0..<item.size)) }
            for start in starts { result += try await read(item.path, start..<start + piece) }
        } catch let error as CloudError where [.notFound, .forbidden].contains(error) { return nil }
        return result
    }
}
