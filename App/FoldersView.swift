import CloudCore
import SwiftUI

struct FoldersTab: View {
    @Environment(SyncStore.self) private var sync
    @State private var adding = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(sync.pairs) { pair in
                    PairRow(pair: pair).listRowSeparator(pair.id == sync.pairs.first?.id ? .hidden : .automatic, edges: .top)
                }
                if !sync.pairs.isEmpty {
                    Text(tr("Эти папки одинаковы на iPhone и на сервере. На телефоне они лежат в приложении «Файлы»: «На iPhone», затем «Nextcloud»."))
                        .font(.footnote).foregroundStyle(.secondary).listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 14, leading: 20, bottom: 14, trailing: 20))
                }
            }
            .listStyle(.plain)
            .overlay {
                if sync.pairs.isEmpty {
                    ContentUnavailableView {
                        Label(tr("Папки на iPhone"), systemImage: "arrow.triangle.2.circlepath")
                    } description: {
                        Text(tr("Выберите папку сервера, и она будет всегда под рукой, даже без интернета. Правки уходят в обе стороны."))
                    } actions: {
                        Button(tr("Выбрать папку")) { adding = true }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                    }
                }
            }
            .refreshable { sync.runAll(); await sync.wait() }
            .navigationTitle(tr("Папки"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(tr("Добавить папку"), systemImage: "plus") { adding = true } }
            }
            .sheet(isPresented: $adding) {
                FolderPicker(title: tr("Папка на сервере"), action: tr("Синхронизировать"), obstacle: sync.obstacle(for:)) { sync.add(remote: $0) }
            }
        }
    }
}

private struct PairRow: View {
    @Environment(SyncStore.self) private var sync
    @Environment(AppSettings.self) private var settings
    let pair: SyncPair
    @State private var removing = false

    private var status: SyncStore.Status { sync.status[pair.id] ?? .idle }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                FolderIcon(accent: settings.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pair.local).font(.body.weight(.semibold)).lineLimit(1)
                    Text(detail).font(.footnote).foregroundStyle(needsAttention ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).lineLimit(3)
                }
                Spacer(minLength: 8)
                if case .running(let value) = status {
                    ProgressRing(value: value.map { Double($0.done) / Double(max($0.total, 1)) } ?? 0.02).frame(width: 26, height: 26)
                }
                Menu {
                    Button(tr("Синхронизировать"), systemImage: "arrow.triangle.2.circlepath") { sync.run(pair) }
                    Button(tr("Открыть в «Файлах»"), systemImage: "folder", action: openInFiles)
                    Button(tr("Убрать"), systemImage: "minus.circle", role: .destructive) { removing = true }
                } label: { Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 44, height: 44).contentShape(.rect) }
                    .accessibilityLabel(tr("Действия"))
                    .padding(.trailing, -12)
            }
            question
            if let copies = sync.conflicts[pair.id], !copies.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(tr("Изменено и на телефоне, и на сервере. Обе версии сохранены:")).font(.footnote.weight(.semibold))
                    ForEach(copies.prefix(5), id: \.self) { Text($0).font(.footnote).foregroundStyle(.secondary) }
                    if copies.count > 5 { Text(tr("и ещё \(copies.count - 5)")).font(.footnote).foregroundStyle(.secondary) }
                    Button(tr("Понятно")) { sync.dismissConflicts(pair) }.font(.footnote.weight(.semibold))
                }
                .padding(.leading, 57)
            }
        }
        .buttonStyle(.borderless)
        .listRowInsets(EdgeInsets(top: 11, leading: 20, bottom: 11, trailing: 20))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 57 }
        .confirmationDialog(tr("Больше не синхронизировать «\(pair.local)»?"), isPresented: $removing, titleVisibility: .visible) {
            Button(tr("Оставить файлы на iPhone")) { sync.remove(pair, deletingLocalFiles: false) }
            Button(tr("Удалить файлы с iPhone"), role: .destructive) { sync.remove(pair, deletingLocalFiles: true) }
            Button(tr("Отменить"), role: .cancel) {}
        } message: { Text(tr("На сервере всё останется. Если удалить файлы с iPhone, пропадут правки, которые ещё не отправлены.")) }
    }

    @ViewBuilder private var question: some View {
        switch status {
        case .confirmDeletion(let local, let remote):
            HStack(spacing: 10) {
                Button(tr("Удалить")) { sync.run(pair, allowMassDeletion: true) }.tint(.red)
                Button(remote >= local ? tr("Вернуть с сервера") : tr("Вернуть на сервер")) { sync.restore(pair) }
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).padding(.leading, 57)
        case .localMissing:
            Button(tr("Скачать снова")) { sync.restore(pair) }.buttonStyle(.bordered).buttonBorderShape(.capsule).padding(.leading, 57)
        default: EmptyView()
        }
    }

    private var needsAttention: Bool {
        switch status { case .idle, .running, .waiting: false; default: true }
    }

    private var detail: String {
        switch status {
        case .idle: pair.lastFinished.map { tr("Обновлено ") + $0.formatted(.relative(presentation: .named)) } ?? tr("Ещё не синхронизировано")
        case .waiting(let reason): reason
        case .running(let value): value.map { tr("\($0.done) из \($0.total): \($0.current)") } ?? tr("Сравниваю…")
        case .failed(let reason): reason
        case .partly(let count, let first): tr("Не удалось: \(plural(count, tr("файл"), tr("файла"), tr("файлов"))), например «\(first)»")
        case .confirmDeletion(let local, let remote):
            remote >= local
                ? tr("С iPhone пропало много файлов (\(remote)). Удалить их и на сервере?")
                : tr("На сервере удалено много файлов (\(local)). Удалить их и с iPhone?")
        case .localMissing: tr("Папку удалили с iPhone. Файлы на сервере на месте.")
        case .remoteMissing: tr("Этой папки на сервере больше нет. Файлы на iPhone на месте.")
        }
    }

    private func openInFiles() {
        guard var parts = URLComponents(url: pair.url, resolvingAgainstBaseURL: false) else { return }
        parts.scheme = "shareddocuments"
        if let url = parts.url { UIApplication.shared.open(url) }
    }
}
