import SwiftUI

/// Журнал для разбора неполадок. Лежит только на этом iPhone и сам никуда не отправляется.
final class Journal: @unchecked Sendable {
    static let shared = Journal()
    let file = URL.applicationSupportDirectory.appending(path: "journal.txt")
    private let queue = DispatchQueue(label: "journal", qos: .utility)
    private let limit = 300_000

    /// Имена файлов и адреса сюда не пишем: журнал могут переслать другому человеку.
    func write(_ text: String) {
        let line = "\(Date.now.formatted(.iso8601)) \(text)\n"
        queue.async { [self] in
            var data = (try? Data(contentsOf: file)) ?? Data()
            data.append(Data(line.utf8))
            if data.count > limit { data = data.suffix(limit / 2) }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    func write(_ place: String, _ error: Error) {
        guard !error.isCancellation else { return }
        let code = error as NSError
        write("\(place): \(code.domain) \(code.code)")
    }

    func read() async -> String {
        await withCheckedContinuation { done in
            queue.async { [self] in done.resume(returning: String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self)) }
        }
    }

    func clear() { queue.async { [self] in try? FileManager.default.removeItem(at: file) } }
}

struct JournalView: View {
    @State private var lines: [String] = []
    @State private var loaded = false

    var body: some View {
        List {
            Section {
                ForEach(Array(lines.enumerated()), id: \.offset) { Text($0.element).font(.caption.monospaced()).textSelection(.enabled) }
            } footer: { if !lines.isEmpty { Text(tr("Без имён файлов и адреса сервера. Журнал хранится только на этом iPhone.")) } }
        }
        .overlay { if loaded, lines.isEmpty { ContentUnavailableView(tr("Журнал пуст"), systemImage: "doc.plaintext", description: Text(tr("Сюда попадут ошибки, если они случатся."))) } }
        .navigationTitle(tr("Журнал"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !lines.isEmpty {
                ShareLink(item: Journal.shared.file)
                Button(tr("Очистить"), systemImage: "trash") { Journal.shared.clear(); lines = [] }
            }
        }
        .task {
            lines = await Journal.shared.read().split(separator: "\n").reversed().map(String.init)
            loaded = true
        }
    }
}
