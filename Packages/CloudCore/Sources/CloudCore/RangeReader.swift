import Foundation

/// Читает файл на сервере кусками с любого места, как обычный файл. Для проигрывателя, который просит данные из своего потока.
public final class RangeReader: @unchecked Sendable {
    public let size: Int64
    private let block: Int64
    private let ahead = 2
    private let fetch: @Sendable (Range<Int64>) async throws -> Data
    private let lock = NSCondition()
    private var ready: [Int64: Result<Data, any Error>] = [:]
    private var tasks: [Int64: Task<Void, Never>] = [:]
    private var recent: [Int64] = []
    private var cancelled = false

    public convenience init(client: CloudClient, path: String, size: Int64) {
        self.init(size: size) { try await client.read(path, $0) }
    }

    init(size: Int64, block: Int64 = 2 * 1024 * 1024, fetch: @escaping @Sendable (Range<Int64>) async throws -> Data) {
        self.size = size
        self.block = block
        self.fetch = fetch
    }

    /// Ждёт данных и возвращает их число; 0 — конец файла, nil — не вышло. Из async-кода не вызывать: поток стоит.
    public func read(at offset: Int64, into buffer: UnsafeMutableRawPointer, count: Int) -> Int? {
        guard offset >= 0, count > 0 else { return nil }
        guard offset < size else { return 0 }
        let index = offset / block
        for attempt in 0..<3 {
            lock.lock()
            start(index)
            for next in index + 1...index + Int64(ahead) { start(next) }
            while ready[index] == nil, !cancelled { lock.wait() }
            guard !cancelled, let result = ready[index] else { lock.unlock(); return nil }
            switch result {
            case .success(let data):
                touch(index)
                lock.unlock()
                let from = Int(offset - index * block)
                guard from < data.count else { return nil }
                let length = min(count, data.count - from)
                data.withUnsafeBytes { buffer.copyMemory(from: $0.baseAddress! + from, byteCount: length) }
                return length
            case .failure:
                // Связь могла моргнуть: пробуем ещё пару раз.
                ready[index] = nil
                lock.unlock()
                if attempt < 2 { Thread.sleep(forTimeInterval: Double(attempt + 1)) }
            }
        }
        return nil
    }

    /// Будит тех, кто ждёт, и прекращает скачивание.
    public func cancel() {
        lock.lock()
        cancelled = true
        tasks.values.forEach { $0.cancel() }
        lock.broadcast()
        lock.unlock()
    }

    // Дальше всё под замком.

    private func start(_ index: Int64) {
        let from = index * block
        guard from < size, ready[index] == nil, tasks[index] == nil, !cancelled else { return }
        let range = from..<min(from + block, size)
        tasks[index] = Task { [weak self, fetch] in
            let result: Result<Data, any Error>
            do {
                let data = try await fetch(range)
                result = data.count == range.count ? .success(data) : .failure(CloudError.badResponse)
            } catch { result = .failure(error) }
            self?.finish(index, result)
        }
    }

    private func finish(_ index: Int64, _ result: Result<Data, any Error>) {
        lock.lock()
        tasks[index] = nil
        ready[index] = result
        touch(index)
        lock.broadcast()
        lock.unlock()
    }

    /// В памяти остаются последние куски, старые забываем.
    private func touch(_ index: Int64) {
        recent.removeAll { $0 == index }
        recent.append(index)
        while recent.count > 8 { ready[recent.removeFirst()] = nil }
    }
}

extension CloudClient {
    /// Часть файла.
    func read(_ path: String, _ range: Range<Int64>) async throws -> Data {
        var request = fileRequest(path)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await transport.data(request)
        try check(response)
        // Сервер без поддержки кусков прислал бы файл целиком.
        guard response.statusCode == 206 || (range.lowerBound == 0 && data.count == range.count) else { throw CloudError.badResponse }
        return data
    }
}
