import CloudCore
import SwiftUI
import UserNotifications

/// Уведомления с сервера. Мгновенно их прислать некому, поэтому приложение спрашивает само: при открытии и когда iOS его разбудит.
@MainActor @Observable
final class Notices {
    private(set) var items: [ServerNotification] = []
    private(set) var loaded = false
    private(set) var problem: String?
    /// Последнее уведомление, о котором человек уже знает.
    @ObservationIgnored private var seen: Int { didSet { UserDefaults.standard.set(seen, forKey: key) } }
    private let key: String
    private let client: CloudClient

    init(client: CloudClient) {
        self.client = client
        key = "notices-" + client.account.id.sha256
        seen = UserDefaults.standard.integer(forKey: "notices-" + client.account.id.sha256)
    }

    func load() async {
        do {
            items = try await client.notifications().sorted { $0.date > $1.date }
            problem = nil
            await announce()
        } catch CloudError.notFound {
            items = []
            problem = tr("На этом сервере уведомления выключены.")
        } catch {
            guard !error.isCancellation else { return }
            problem = error.russian
        }
        loaded = true
    }

    /// Новое показываем на экране iPhone, только если приложение сейчас не открыто.
    private func announce() async {
        let new = items.filter { $0.id > seen }
        guard let last = new.map(\.id).max() else { return }
        seen = last
        guard AppSettings.shared.notifies, UIApplication.shared.applicationState != .active else { return }
        for item in new.prefix(5).reversed() {
            let content = UNMutableNotificationContent()
            content.title = item.subject
            content.body = item.message
            content.sound = .default
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "server-\(item.id)", content: content, trigger: nil))
        }
    }

    func dismiss(_ item: ServerNotification) {
        items.removeAll { $0.id == item.id }
        Task { try? await client.dismiss(item) }
    }

    func dismissAll() {
        items = []
        Task { try? await client.dismissAllNotifications() }
    }
}

struct FeedView: View {
    enum Page: String, CaseIterable, Identifiable {
        case notices = "Уведомления", events = "События"
        var id: Self { self }
    }

    @Environment(Session.self) private var session
    @Environment(Notices.self) private var notices
    @State private var page: Page = .notices
    @State private var events: [ActivityEvent] = []
    @State private var complete = false
    @State private var problem: String?

    /// О том, что лежит в скрытых папках, лента не рассказывает.
    private var visible: [ActivityEvent] { events.filter { event in !(event.path.map(session.hidden.covers) ?? false) } }

    var body: some View {
        List {
            if page == .notices {
                ForEach(notices.items) { item in
                    row(symbol(app: item.app), item.subject, item.message, item.date)
                        .contentShape(.rect)
                        .onTapGesture { if let link = item.link, ["http", "https"].contains(link.scheme) { UIApplication.shared.open(link) } }
                        .swipeActions { Button(tr("Убрать"), systemImage: "checkmark") { notices.dismiss(item) }.tint(.green) }
                }
            } else {
                ForEach(visible) { row(symbol(type: $0.type), $0.subject, $0.message, $0.date) }
                if !complete, !events.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).listRowSeparator(.hidden).id(events.count).task { await more() }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            switch page {
            case .notices where notices.items.isEmpty:
                if !notices.loaded { ProgressView() }
                else { ContentUnavailableView(notices.problem ?? tr("Новых уведомлений нет"), systemImage: "bell") }
            case .events where visible.isEmpty:
                if let problem { ContentUnavailableView(problem, systemImage: "wifi.exclamationmark") }
                else if complete { ContentUnavailableView(tr("Событий пока нет"), systemImage: "clock") }
                else { ProgressView() }
            default: EmptyView()
            }
        }
        .safeAreaInset(edge: .top) {
            Picker(tr("Раздел"), selection: $page) { ForEach(Page.allCases) { Text(tr(key: $0.rawValue)).tag($0) } }
                .pickerStyle(.segmented).padding(.horizontal, 20).padding(.vertical, 8).background(.bar)
        }
        .navigationTitle(tr("Что нового"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if page == .notices, !notices.items.isEmpty { Button(tr("Убрать все")) { notices.dismissAll() } } }
        .refreshable { if page == .notices { await notices.load() } else { await reload() } }
        .task { await notices.load() }
        .task(id: page) { if page == .events, events.isEmpty { await reload() } }
    }

    private func row(_ symbol: String, _ title: String, _ detail: String, _ date: Date) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: 26).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(4)
                if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(4) }
                Text(date.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func symbol(app: String) -> String {
        switch app {
        case "files_sharing": "person.2"
        case "comments": "text.bubble"
        case "calendar", "dav": "calendar"
        case "updatenotification": "arrow.down.app"
        case "spreed": "message"
        default: "bell"
        }
    }

    private func symbol(type: String) -> String {
        if type.contains("deleted") { return "trash" }
        if type.contains("restored") { return "arrow.uturn.backward" }
        if type.contains("created") { return "plus.circle" }
        if type.contains("changed") { return "pencil" }
        if type.contains("favorite") { return "star" }
        if type.contains("shared") || type.contains("link") { return "person.2" }
        if type.contains("comment") { return "text.bubble" }
        return "clock"
    }

    private func reload() async {
        do {
            let new = try await session.client.activity()
            events = new
            // Похожие события сервер склеивает, поэтому короткая страница ещё не конец.
            complete = new.isEmpty
            problem = nil
        } catch CloudError.notFound {
            problem = tr("На этом сервере лента событий выключена.")
        } catch { if !error.isCancellation { problem = error.russian } }
    }

    private func more() async {
        guard let last = events.last, let next = try? await session.client.activity(before: last.id) else { complete = true; return }
        events += next.filter { new in !events.contains { $0.id == new.id } }
        complete = next.isEmpty
    }
}

struct StatusView: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var status = UserStatus()
    @State private var duration: Duration = .never
    @State private var loaded = false
    @State private var busy = false
    @State private var problem: String?
    let saved: (UserStatus) -> Void

    private enum Duration: String, CaseIterable, Identifiable {
        case never = "Не убирать", halfHour = "Через 30 минут", hour = "Через час", fourHours = "Через 4 часа", today = "Сегодня вечером"
        var id: Self { self }
        var date: Date? {
            switch self {
            case .never: nil
            case .halfHour: Date(timeIntervalSinceNow: 1800)
            case .hour: Date(timeIntervalSinceNow: 3600)
            case .fourHours: Date(timeIntervalSinceNow: 4 * 3600)
            case .today: Calendar.current.dateInterval(of: .day, for: .now)?.end
            }
        }
    }

    private let icons = ["💬", "📅", "🎧", "🚌", "🏡", "🤒", "🌴", "☕️", "🎉"]

    var body: some View {
        Form {
            if let problem { Section { Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) } }
            Section {
                ForEach([UserStatus.Kind.online, .away, .dnd, .invisible], id: \.self) { kind in
                    Button { status.kind = kind } label: {
                        HStack(spacing: 14) {
                            Image(systemName: kind.symbol).foregroundStyle(kind.color).frame(width: 24)
                            Text(kind.title).foregroundStyle(.primary)
                            Spacer()
                            if status.kind == kind { Image(systemName: "checkmark").foregroundStyle(.tint) }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            Section(tr("Сообщение")) {
                TextField(tr("Чем вы заняты"), text: Binding(get: { status.message ?? "" }, set: { status.message = $0 }))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(icons, id: \.self) { icon in
                            Button { status.icon = status.icon == icon ? nil : icon } label: {
                                Text(icon).font(.title2).frame(width: 44, height: 44)
                                    .background(status.icon == icon ? AnyShapeStyle(.tint.opacity(0.25)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: .circle)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Picker(tr("Убрать"), selection: $duration) { ForEach(Duration.allCases) { Text(tr(key: $0.rawValue)).tag($0) } }
            }
            if status.message?.isEmpty == false || status.icon != nil {
                Section { Button(tr("Очистить сообщение"), role: .destructive) { status.message = nil; status.icon = nil } }
            }
        }
        .disabled(busy || !loaded)
        .navigationTitle(tr("Статус"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button(tr("Сохранить")) { save() }.disabled(busy || !loaded) }
        .task {
            do {
                if let current = try await session.client.userStatus() { status = current }
                if status.kind == .offline || status.kind == .busy { status.kind = .online }
                loaded = true
            } catch { problem = error.russian }
        }
    }

    private func save() {
        busy = true
        // Значок без слов сервер не покажет, поэтому без текста убираем и его.
        if status.message?.trimmingCharacters(in: .whitespaces).isEmpty != false { status.icon = nil }
        status.clearAt = duration.date
        Task {
            defer { busy = false }
            do {
                try await session.client.setStatus(status)
                saved(status)
                dismiss()
            } catch { problem = error.russian }
        }
    }
}

extension UserStatus.Kind {
    var title: String {
        switch self {
        case .online: tr("В сети")
        case .away: tr("Отошёл")
        case .busy: tr("Занят")
        case .dnd: tr("Не беспокоить")
        case .invisible: tr("Невидимка")
        case .offline: tr("Не в сети")
        }
    }

    var symbol: String {
        switch self {
        case .online: "circle.fill"
        case .away: "moon.fill"
        case .busy, .dnd: "minus.circle.fill"
        case .invisible, .offline: "circle"
        }
    }

    var color: Color {
        switch self {
        case .online: .green
        case .away: .orange
        case .busy, .dnd: .red
        case .invisible, .offline: .secondary
        }
    }
}
