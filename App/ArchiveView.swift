import CloudArchive
import CloudCore
import QuickLook
import SwiftUI

/// Что внутри архива: посмотреть один файл или распаковать всё на сервер.
struct ArchiveView: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let show: FileOpener.ArchiveShow
    @State private var entries: [ArchiveEntry]?
    @State private var problem: String?
    @State private var password = ""
    @State private var accepted: String?
    @State private var asking = false
    /// Что сделать, когда введут пароль.
    @State private var waiting: Work?
    @State private var choosing = false
    @State private var task: Task<Void, Never>?
    @State private var progress = 0.0
    @State private var opened: URL?

    private enum Work { case look(ArchiveEntry), unpack(String) }
    private var home: String { RemotePath.parent(show.item.path) }

    var body: some View {
        NavigationStack {
            level("")
                .navigationDestination(for: String.self) { level($0) }
        }
        .safeAreaInset(edge: .bottom) { if entries?.isEmpty == false { bottom } }
        .task { await read() }
        .interactiveDismissDisabled(task != nil)
        .quickLookPreview($opened)
        .sheet(isPresented: $choosing) {
            FolderPicker(title: tr("Куда распаковать"), action: tr("Распаковать сюда"), obstacle: { _ in nil }) { start(.unpack($0)) }
        }
        .alert(tr("Архив с паролем"), isPresented: $asking) {
            // Обычное поле: пароль от архива чаще пересылают в сообщении, и видеть его при вводе удобнее.
            TextField(tr("Пароль"), text: $password).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(tr("Открыть")) { accepted = password; if let waiting { start(waiting) } }
            Button(tr("Отменить"), role: .cancel) { waiting = nil }
        }
        .onDisappear { task?.cancel() }
    }

    // MARK: Список

    private struct Row: Identifiable { let id: String; let entry: ArchiveEntry?; let count: Int }

    /// Папки в архиве часто только подразумеваются путями файлов.
    private func rows(_ folder: String) -> [Row] {
        var folders: [String: Int] = [:], files: [Row] = []
        for entry in entries ?? [] where RemotePath.isInside(entry.path, folder) {
            let rest = folder.isEmpty ? entry.path : String(entry.path.dropFirst(folder.count + 1))
            guard let first = rest.split(separator: "/").first.map(String.init) else { continue }
            if first == rest, !entry.isFolder { files.append(Row(id: entry.path, entry: entry, count: 0)) }
            else { folders[RemotePath.join(folder, first), default: 0] += entry.isFolder ? 0 : 1 }
        }
        return folders.map { Row(id: $0.key, entry: nil, count: $0.value) }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
            + files.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    private func level(_ folder: String) -> some View {
        List(rows(folder)) { row in
            if let entry = row.entry {
                Button { start(.look(entry)) } label: {
                    line(FileKind(name: entry.name, type: "").symbol, entry.name, entry.size.map(\.bytes) ?? "", locked: entry.isEncrypted)
                }
                .buttonStyle(.plain).disabled(task != nil)
            } else {
                NavigationLink(value: row.id) { line("folder.fill", RemotePath.name(row.id), plural(row.count, tr("файл"), tr("файла"), tr("файлов")), locked: false) }
            }
        }
        .listStyle(.plain)
        .overlay {
            if let problem, entries == nil { ContentUnavailableView(tr("Архив не открылся"), systemImage: "doc.zipper", description: Text(problem)) }
            else if entries == nil { ProgressView() }
            else if entries?.isEmpty == true { ContentUnavailableView(tr("В архиве нет файлов"), systemImage: "doc.zipper") }
        }
        .navigationTitle(folder.isEmpty ? show.item.name : RemotePath.name(folder))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if folder.isEmpty { ToolbarItem(placement: .cancellationAction) { Button(tr("Закрыть")) { dismiss() }.disabled(task != nil) } } }
    }

    private func line(_ symbol: String, _ name: String, _ detail: String, locked: Bool) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.title3).foregroundStyle(.tint).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.body.weight(.semibold)).lineLimit(2)
                if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            if locked { Image(systemName: "lock.fill").font(.footnote).foregroundStyle(.secondary).accessibilityLabel(tr("С паролем")) }
        }
        .frame(minHeight: 44).contentShape(.rect)
    }

    private var bottom: some View {
        VStack(spacing: 10) {
            if let problem { Text(problem).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center) }
            if task != nil {
                ProgressView(value: progress)
                HStack {
                    Text(tr("Не закрывайте приложение, пока идёт распаковка.")).font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button(tr("Остановить")) { task?.cancel() }.font(.subheadline.weight(.semibold))
                }
            } else {
                Button { start(.unpack(home)) } label: { Text(tr("Распаковать рядом")).font(.headline).frame(maxWidth: .infinity, minHeight: 30) }
                    .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                Button(tr("В другую папку…")) { choosing = true }.font(.subheadline.weight(.semibold))
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12).background(.bar)
    }

    // MARK: Работа

    private func read() async {
        guard entries == nil else { return }
        let file = show.file, name = show.item.name
        do { entries = try await Task.detached { try Archive.entries(of: file, named: name) }.value } catch { problem = error.russian }
    }

    private func start(_ work: Work) {
        guard task == nil else { return }
        problem = nil
        let locked = switch work {
        case .look(let entry): entry.isEncrypted
        case .unpack: entries?.contains(where: \.isEncrypted) == true
        }
        if locked, accepted == nil { waiting = work; password = ""; asking = true; return }
        waiting = nil
        progress = 0
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task {
            defer { task = nil; UIApplication.shared.isIdleTimerDisabled = false }
            do {
                switch work {
                case .look(let entry): opened = try await Self.take(entry, from: show.file, named: show.item.name, password: accepted)
                case .unpack(let folder):
                    let file = show.file, name = show.item.name, password = accepted, client = session.client
                    let report: ProgressHandler = { value in Task { @MainActor in progress = value } }
                    // Распаковка тяжёлая, экрану она мешать не должна.
                    let unpacking = Task.detached { try await client.unpack(file, named: name, password: password, to: folder, progress: report) }
                    defer { session.touch() }
                    _ = try await withTaskCancellationHandler { try await unpacking.value } onCancel: { unpacking.cancel() }
                    // Пока закрывается окошко пароля или выбора папки, iOS просьбу закрыть экран пропускает: повторяем, пока не уйдёт.
                    for _ in 0..<5 where !Task.isCancelled { dismiss(); try? await Task.sleep(for: .seconds(1)) }
                }
            } catch {
                if (error as? ArchiveError) == .password { accepted = nil }
                if !error.isCancellation { problem = error.russian }
            }
        }
    }

    private static func take(_ entry: ArchiveEntry, from file: URL, named name: String, password: String?) async throws -> URL? {
        let folder = URL.temporaryDirectory.appending(path: "archive-" + UUID().uuidString)
        return try await Task.detached {
            var result: URL?
            try await Archive.extract(file, named: name, password: password, only: [entry.path]) { _, unpacked in
                guard let unpacked else { return }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let place = folder.appending(path: entry.name)
                try FileManager.default.moveItem(at: unpacked, to: place)
                result = place
            }
            return result
        }.value
    }
}
