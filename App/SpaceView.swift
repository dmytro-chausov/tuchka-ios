import CloudCore
import SwiftUI

/// Что занимает место: большие файлы, копии и корзина.
struct SpaceView: View {
    @Environment(Session.self) private var session
    let push: (FilesRoute) -> Void
    @State private var page: Page = .large
    @State private var large: [RemoteItem] = []
    @State private var trash: Int64?
    @State private var loaded = false
    @State private var problem: String?
    @State private var copies: [Copies]?
    @State private var searching = false
    @State private var progress = 0.0
    @State private var copiesProblem: String?
    @State private var thinning: Copies?

    enum Page: String, CaseIterable, Identifiable {
        case large = "Большие файлы", copies = "Копии"
        var id: Self { self }
    }

    var body: some View {
        List {
            if let trash, trash > 0 {
                Button { push(.trash) } label: {
                    HStack {
                        Label(tr("Корзина"), systemImage: "trash")
                        Spacer()
                        Text(trash.bytes).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            Picker(tr("Показать"), selection: $page) { ForEach(Page.allCases) { Text(tr(key: $0.rawValue)).tag($0) } }
                .pickerStyle(.segmented).listRowSeparator(.hidden)
            switch page {
            case .large:
                ForEach(session.hidden.visible(large)) { ItemRow(item: $0, push: push, showsPlace: true) }
                if !loaded { ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden) }
                if let problem { Text(problem).foregroundStyle(.secondary) }
            case .copies: copiesRows
            }
        }
        .listStyle(.plain)
        .refreshable { await load() }
        .task(id: session.revision) { await load() }
        .task(id: searching) { if searching { await findCopies() } }
        .navigationTitle(tr("Что занимает место"))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(tr("Оставить один файл?"), isPresented: Binding(get: { thinning != nil }, set: { if !$0 { thinning = nil } }),
                            titleVisibility: .visible, presenting: thinning) { group in
            Button(tr("Удалить лишние: \(group.files.count - 1)"), role: .destructive) { thin(group) }
            Button(tr("Отменить"), role: .cancel) {}
        } message: { group in
            Text(tr("Останется «\(group.files[0].path)». Остальные уйдут в корзину, оттуда их можно вернуть."))
        }
    }

    @ViewBuilder private var copiesRows: some View {
        if searching {
            VStack(spacing: 10) {
                ProgressView(value: progress)
                Text(tr("Сравниваю файлы на сервере")).font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.vertical, 12).listRowSeparator(.hidden)
        } else if let copies {
            // Группу, где хоть один файл в скрытой папке, не показываем.
            let shown = copies.filter { session.hidden.visible($0.files).count == $0.files.count }
            if shown.isEmpty { Text(tr("Одинаковых файлов нет.")).foregroundStyle(.secondary).listRowSeparator(.hidden) }
            else { Text(tr("Можно освободить \(shown.reduce(0) { $0 + $1.extra }.bytes)")).font(.headline).listRowSeparator(.hidden) }
            ForEach(shown) { group in
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(group.files) { file in
                        Button { session.opener.open(file) } label: { ItemLabel(item: file, showsPlace: true) }.buttonStyle(.plain)
                    }
                    if group.files.dropFirst().allSatisfy(\.canDelete) {
                        Button(tr("Оставить один, освободить \(group.extra.bytes)")) { thinning = group }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule).font(.subheadline.weight(.semibold))
                    }
                }
                .padding(.vertical, 6)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text(tr("Приложение найдёт одинаковые файлы больше 100 КБ. Сравниваются размер, начало, середина и конец, поэтому большие файлы целиком не скачиваются."))
                    .font(.subheadline).foregroundStyle(.secondary)
                if let copiesProblem { Text(copiesProblem).font(.subheadline).foregroundStyle(.red) }
                Button(tr("Найти копии")) { searching = true }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
            }
            .padding(.vertical, 8).listRowSeparator(.hidden)
        }
    }

    private func load() async {
        do {
            large = try await session.client.largest()
            problem = nil
        } catch {
            guard !error.isCancellation else { return }
            problem = error.russian
        }
        loaded = true
        // Корзина на сервере бывает выключена.
        trash = (try? await session.client.trash())?.reduce(0) { $0 + $1.size }
    }

    private func findCopies() async {
        progress = 0
        copiesProblem = nil
        do {
            copies = try await session.client.copies { value in Task { @MainActor in progress = value } }
        } catch { if !error.isCancellation { copiesProblem = error.russian } }
        searching = false
    }

    private func thin(_ group: Copies) {
        session.perform { client in
            // Сначала убеждаемся, что остающийся файл на месте и тот же.
            guard try await client.item(at: group.files[0].path).etag == group.files[0].etag else { throw CloudError.changedOnServer }
            // Если файл с тех пор изменился, сервер его не удалит.
            for file in group.files.dropFirst() { try await client.delete(file.path, ifMatches: file.etag) }
        }
        copies?.removeAll { $0.id == group.id }
    }
}
