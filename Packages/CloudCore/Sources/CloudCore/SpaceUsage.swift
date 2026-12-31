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
        var result = Data("\(item.size)/".utf8)
        do { for piece in Self.pieces(item.size) { result += try await read(item.path, piece) } }
        catch let error as CloudError where [.notFound, .forbidden].contains(error) { return nil }
        return result
    }

    private static func pieces(_ size: Int64) -> [Range<Int64>] {
        let piece: Int64 = 65_536
        if size <= 0 { return [] }
        return size <= piece * 3 ? [0..<size] : [0, size / 2, size - piece].map { $0..<$0 + piece }
    }

    /// Лежит ли на сервере тот же файл, что и на телефоне: совпадают размер, начало, середина и конец.
    public func isSame(_ file: URL, as item: RemoteItem) async throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard item.size > 0, try handle.seekToEnd() == UInt64(item.size) else { return false }
        for piece in Self.pieces(item.size) {
            try handle.seek(toOffset: UInt64(piece.lowerBound))
            guard let mine = try handle.read(upToCount: piece.count), mine.count == piece.count else { return false }
            do { if try await read(item.path, piece) != mine { return false } }
            catch let error as CloudError where [.notFound, .forbidden].contains(error) { return false }
        }
        return true
    }
}
