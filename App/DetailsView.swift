import CloudCore
import SwiftUI

/// Доступ, прежние версии и комментарии одного файла или папки.
struct DetailsView: View {
    enum Page: String, CaseIterable, Identifiable {
        case access = "Доступ", versions = "Версии", comments = "Комментарии"
        var id: Self { self }
    }

    @Environment(\.dismiss) private var dismiss
    let item: RemoteItem
    @State var page: Page = .access

    private var pages: [Page] { item.isFolder ? [.access, .comments] : Page.allCases }

    var body: some View {
        NavigationStack {
            Group {
                switch page {
                case .access: AccessPage(item: item)
                case .versions: VersionsPage(item: item, close: { dismiss() })
                case .comments: CommentsPage(item: item)
                }
            }
            .safeAreaInset(edge: .top) {
                Picker(tr("Раздел"), selection: $page) { ForEach(pages) { Text(tr(key: $0.rawValue)).tag($0) } }
                    .pickerStyle(.segmented).padding(.horizontal, 20).padding(.vertical, 8).background(.bar)
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(tr("Готово")) { dismiss() } } }
        }
    }
}

private struct AccessPage: View {
    @Environment(Session.self) private var session
    let item: RemoteItem
    @State private var shares: [Share] = []
    @State private var loaded = false
    @State private var problem: String?
    @State private var busy = false
    @State private var search = ""
    @State private var found: [ShareTarget] = []

    private var links: [Share] { shares.filter { $0.kind == .link } }
    private var people: [Share] { shares.filter { $0.kind != .link } }

    var body: some View {
        Form {
            if let problem { Section { Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) } }
            if item.canShare {
                Section {
                    ForEach(links) { link in
                        NavigationLink { ShareEditor(share: link, item: item, changed: load) } label: { row(link, symbol: "link", title: link.label.isEmpty ? tr("Ссылка") : link.label) }
                    }
                    Button(tr("Создать ссылку"), systemImage: "plus") { act { _ = try await $0.createLink(item.path) } }
                } header: { Text(tr("По ссылке")) } footer: { Text(tr("Ссылку откроет любой, у кого она есть. Пароль и срок можно задать, нажав на неё.")) }
                Section(tr("Люди на сервере")) {
                    ForEach(people) { share in
                        NavigationLink { ShareEditor(share: share, item: item, changed: load) } label: {
                            row(share, symbol: share.kind == .group || share.kind == .team ? "person.2.fill" : "person.fill", title: share.recipient)
                        }
                    }
                    TextField(tr("Имя человека или группы"), text: $search).autocorrectionDisabled()
                    ForEach(found) { target in
                        Button {
                            search = ""
                            act { _ = try await $0.share(item.path, with: target, permissions: .read) }
                        } label: { Label(target.name, systemImage: target.kind == .group ? "person.2" : "person.badge.plus") }
                    }
                }
            } else {
                Section { Text(tr("Владелец не разрешил делиться этим дальше.")).foregroundStyle(.secondary) }
            }
        }
        .disabled(busy)
        .overlay { if !loaded { ProgressView() } }
        .task { await load() }
        .task(id: search) {
            let text = search.trimmingCharacters(in: .whitespaces)
            guard text.count > 1, (try? await Task.sleep(for: .milliseconds(350))) != nil else { return found = [] }
            let taken = Set(people.map(\.recipient))
            found = ((try? await session.client.shareTargets(text, folder: item.isFolder)) ?? []).filter { !taken.contains($0.name) }
        }
    }

    private func row(_ share: Share, symbol: String, title: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail(share)).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func detail(_ share: Share) -> String {
        var parts = [share.permissions.contains(.update) ? tr("Можно менять") : tr("Только просмотр")]
        if share.hasPassword { parts.append(tr("с паролем")) }
        if let day = share.expires.flatMap(ShareEditor.day) { parts.append(tr("до ") + day.formatted(date: .abbreviated, time: .omitted)) }
        return parts.joined(separator: ", ")
    }

    private func act(_ work: @escaping (CloudClient) async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await work(session.client)
                await load()
            } catch { problem = error.sharing }
        }
    }

    private func load() async {
        do {
            shares = try await session.client.shares(of: item.path)
            problem = nil
        } catch { if !error.isCancellation { problem = error.sharing } }
        loaded = true
    }
}

private extension Error {
    /// Отказ при выдаче доступа почти всегда означает правило сервера.
    var sharing: String {
        switch self as? CloudError {
        case .forbidden: tr("Сервер не разрешил. Возможно, ссылки на нём запрещены или нужен пароль.")
        case .http(400): tr("Сервер не принял настройку. Возможно, пароль слишком простой.")
        case .notFound: tr("На сервере выключен общий доступ.")
        default: russian
        }
    }
}

private struct ShareEditor: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let share: Share
    let item: RemoteItem
    let changed: () async -> Void
    @State private var label = ""
    @State private var note = ""
    @State private var editable = false
    @State private var protected = false
    @State private var password = ""
    @State private var expires = false
    @State private var until = Date(timeIntervalSinceNow: 7 * 86400)
    @State private var hidesDownload = false
    @State private var problem: String?
    @State private var busy = false
    @State private var removing = false

    private static let format: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func day(_ text: String) -> Date? { format.date(from: text) }

    var body: some View {
        Form {
            if let problem { Section { Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.red) } }
            if let link = share.link {
                Section {
                    ShareLink(item: link) { Label(tr("Отправить ссылку"), systemImage: "square.and.arrow.up") }
                    Button(tr("Скопировать"), systemImage: "doc.on.doc") { UIPasteboard.general.url = link }
                }
                Section { TextField(tr("Название ссылки"), text: $label) }
            }
            Section {
                Toggle(item.isFolder ? tr("Можно менять и добавлять файлы") : tr("Можно менять"), isOn: $editable)
                if share.kind == .link {
                    Toggle(tr("Спрятать кнопку скачивания"), isOn: $hidesDownload)
                    Toggle(tr("Пароль"), isOn: $protected)
                    if protected { SecureField(share.hasPassword ? tr("Прежний пароль, можно сменить") : tr("Новый пароль"), text: $password).textContentType(.newPassword) }
                }
                Toggle(tr("Срок действия"), isOn: $expires)
                if expires { DatePicker(tr("Последний день"), selection: $until, in: Date.now..., displayedComponents: .date) }
            }
            Section(tr("Сообщение")) { TextField(tr("Увидит тот, кому открыт доступ"), text: $note, axis: .vertical) }
            Section {
                Button(tr("Закрыть доступ"), role: .destructive) { removing = true }
                    .confirmationDialog(tr("Закрыть доступ?"), isPresented: $removing, titleVisibility: .visible) {
                        Button(tr("Закрыть доступ"), role: .destructive) { act { try await $0.remove(share) } }
                        Button(tr("Отменить"), role: .cancel) {}
                    } message: { Text(share.kind == .link ? tr("Ссылка сразу перестанет работать.") : tr("Человек больше не увидит этот файл.")) }
            }
        }
        .disabled(busy)
        .navigationTitle(share.kind == .link ? tr("Ссылка") : share.recipient)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(tr("Сохранить")) { act { [changes] in try await $0.update(share, changes) } }
                    .disabled(protected && !share.hasPassword && password.isEmpty)
            }
        }
        .onAppear {
            label = share.label
            note = share.note
            editable = share.permissions.contains(.update)
            protected = share.hasPassword
            hidesDownload = share.hidesDownload
            if let day = share.expires.flatMap(Self.day) { expires = true; until = day }
        }
    }

    /// Только то, что человек поменял.
    private var changes: ShareChanges {
        var new = ShareChanges()
        if editable != share.permissions.contains(.update) {
            // Право «делиться дальше» здесь не показываем, поэтому и не трогаем.
            new.permissions = (editable ? Share.Permissions.edit(folder: item.isFolder) : .read).union(share.permissions.intersection(.share))
        }
        if !protected, share.hasPassword { new.password = "" }
        if protected, !password.isEmpty { new.password = password }
        let day = expires ? Self.format.string(from: until) : ""
        if day != share.expires ?? "" { new.expires = day }
        if label != share.label { new.label = label }
        if note != share.note { new.note = note }
        if hidesDownload != share.hidesDownload { new.hidesDownload = hidesDownload }
        return new
    }

    private func act(_ work: @escaping (CloudClient) async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await work(session.client)
                await changed()
                dismiss()
            } catch { problem = error.sharing }
        }
    }
}

private struct VersionsPage: View {
    @Environment(Session.self) private var session
    let item: RemoteItem
    let close: () -> Void
    @State private var versions: [FileVersion] = []
    @State private var loaded = false
    @State private var problem: String?
    @State private var chosen: FileVersion?

    var body: some View {
        List(versions) { version in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(version.modified.formatted(date: .abbreviated, time: .shortened)).font(.body.weight(.semibold))
                    Text([version.label, version.size.bytes].filter { !$0.isEmpty }.joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Menu(tr("Действия"), systemImage: "ellipsis") {
                    Button(tr("Посмотреть"), systemImage: "eye") { close(); session.opener.open(version, of: item) }
                    if item.permissions.isEmpty || item.permissions.contains("W") {
                        Button(tr("Вернуть эту версию"), systemImage: "arrow.uturn.backward") { chosen = version }
                    }
                }
                .labelStyle(.iconOnly).frame(width: 44, height: 44)
            }
        }
        .overlay {
            if versions.isEmpty {
                if !loaded { ProgressView() }
                else { ContentUnavailableView(problem ?? tr("Прежних версий нет"), systemImage: "clock.arrow.circlepath",
                                              description: Text(problem == nil ? tr("Сервер сохранит их, когда файл поменяется.") : "")) }
            }
        }
        .task { await load() }
        .confirmationDialog(tr("Вернуть эту версию?"), isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }),
                            titleVisibility: .visible, presenting: chosen) { version in
            Button(tr("Вернуть")) { session.perform { try await $0.restore(version, of: item) }; close() }
            Button(tr("Отменить"), role: .cancel) {}
        } message: { _ in Text(tr("Нынешняя тоже сохранится в этом списке.")) }
    }

    private func load() async {
        do { versions = try await session.client.versions(of: item) }
        catch CloudError.notFound { problem = nil }
        catch { if !error.isCancellation { problem = error.russian } }
        loaded = true
    }
}

private struct CommentsPage: View {
    @Environment(Session.self) private var session
    let item: RemoteItem
    @State private var comments: [FileComment] = []
    @State private var loaded = false
    @State private var problem: String?
    @State private var text = ""
    @State private var busy = false

    var body: some View {
        List {
            if let problem { Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
            ForEach(comments) { comment in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(comment.authorName).font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(comment.created.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(comment.text).textSelection(.enabled)
                }
                .swipeActions(allowsFullSwipe: false) {
                    if comment.author == session.account.userID {
                        Button(tr("Удалить"), systemImage: "trash") { act { try await $0.deleteComment(comment, on: item) } }.tint(.red)
                    }
                }
            }
        }
        .overlay {
            if comments.isEmpty, problem == nil {
                if loaded { ContentUnavailableView(tr("Комментариев нет"), systemImage: "text.bubble", description: Text(tr("Их видят все, у кого есть доступ к файлу."))) }
                else { ProgressView() }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 10) {
                TextField(tr("Комментарий"), text: $text, axis: .vertical).lineLimit(1...4)
                    .padding(.horizontal, 16).padding(.vertical, 10).background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 22))
                Button(tr("Отправить"), systemImage: "arrow.up.circle.fill") {
                    act { [text] in try await $0.addComment(text, on: item); await MainActor.run { self.text = "" } }
                }
                .labelStyle(.iconOnly).font(.title)
                .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 16).padding(.vertical, 8).background(.bar)
        }
        .task { await load() }
    }

    private func act(_ work: @escaping (CloudClient) async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await work(session.client)
                await load()
            } catch { problem = error.russian }
        }
    }

    private func load() async {
        do {
            comments = try await session.client.comments(on: item)
            problem = nil
        } catch { if !error.isCancellation { problem = error.russian } }
        loaded = true
    }
}
