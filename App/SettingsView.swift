import CloudCore
import SwiftUI
import UserNotifications

struct SettingsTab: View {
    @Environment(AppModel.self) private var app
    @Environment(Session.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(PhotoUploader.self) private var uploader
    @State private var cacheSize: Int64?
    @State private var leaving = false
    @State private var adding = false
    @State private var status: UserStatus?
    @State private var path: [FilesRoute] = []
    @Environment(HiddenFolders.self) private var hidden

    var body: some View {
        @Bindable var settings = settings
        NavigationStack(path: $path) {
            Form {
                Section {
                    HStack(spacing: 16) {
                        Text(session.account.displayName.prefix(1).uppercased())
                            .font(.title2.bold()).foregroundStyle(.white).frame(width: 54, height: 54)
                            .background(LinearGradient(colors: [settings.accent.top, settings.accent.bottom], startPoint: .top, endPoint: .bottom), in: .circle)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(session.account.displayName).font(.title3.bold())
                            Text(session.account.server.host() ?? session.account.server.absoluteString).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    NavigationLink { StatusView { status = $0 } } label: {
                        if let status, status.message?.isEmpty == false || status.kind != .offline {
                            Label {
                                Text([status.icon, status.message?.isEmpty == false ? status.message : status.kind.title].compactMap { $0 }.joined(separator: " "))
                            } icon: { Image(systemName: status.kind.symbol).foregroundStyle(status.kind.color) }
                        } else { Label(tr("Поставить статус"), systemImage: "face.smiling") }
                    }
                    if let storage = settings.storage {
                        LabeledContent(tr("Занято"), value: storage.used.bytes)
                        LabeledContent(tr("Выделено"), value: storage.total?.bytes ?? tr("Безлимитно"))
                    }
                }
                Section(tr("Аккаунты")) {
                    ForEach(settings.accounts.filter { $0.id != session.account.id }) { account in
                        Button { app.switchTo(account) } label: {
                            LabeledContent(account.displayName, value: account.server.host() ?? "").foregroundStyle(.primary)
                        }
                    }
                    Button(tr("Добавить аккаунт"), systemImage: "person.badge.plus") { adding = true }
                }
                Section {
                    NavigationLink { TransfersView() } label: { Label(tr("Передачи"), systemImage: "arrow.up.arrow.down").badge(session.uploads.failures) }
                    NavigationLink(value: FilesRoute.feed) { Label(tr("Что нового"), systemImage: "bell").badge(session.notices.items.count) }
                    ForEach([CollectionView.Kind.recent, .favorites, .sharedWithMe, .sharedByMe], id: \.self) { kind in
                        NavigationLink(value: FilesRoute.collection(kind)) { Label(kind.title, systemImage: kind.symbol) }
                    }
                    NavigationLink(value: FilesRoute.music) { Label(tr("Музыка"), systemImage: "music.note") }
                    NavigationLink(value: FilesRoute.offline) { Label(tr("Без интернета"), systemImage: "arrow.down.circle") }
                    NavigationLink(value: FilesRoute.space) { Label(tr("Что занимает место"), systemImage: "internaldrive") }
                    NavigationLink { PhoneCleanerView() } label: { Label(tr("Освободить iPhone"), systemImage: "iphone") }
                    NavigationLink(value: FilesRoute.trash) { Label(tr("Корзина"), systemImage: "trash") }
                    NavigationLink(value: FilesRoute.hidden("")) { Label(tr("Скрытые папки"), systemImage: "eye.slash") }
                }
                Section(tr("Цвет")) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 10)], spacing: 14) {
                        ForEach(Accent.allCases) { accent in
                            Button { settings.accent = accent } label: {
                                Circle()
                                    .fill(LinearGradient(colors: [accent.top, accent.bottom], startPoint: .top, endPoint: .bottom))
                                    .frame(width: 40, height: 40)
                                    .overlay { if settings.accent == accent { Image(systemName: "checkmark").font(.headline).foregroundStyle(.white) } }
                                    .padding(4)
                                    .overlay { if settings.accent == accent { Circle().stroke(accent.bottom, lineWidth: 2) } }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(accent.title)
                            .accessibilityAddTraits(settings.accent == accent ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 6)
                    Picker(tr("Тема"), selection: $settings.appearance) {
                        ForEach(AppSettings.Appearance.allCases) { Text($0.title).tag($0) }
                    }
                }
                Section {
                    Picker(tr("Язык"), selection: $settings.language) {
                        ForEach(AppSettings.Language.allCases) { Text($0.title).tag($0) }
                    }
                    .onChange(of: settings.language) { session.tellExtensions() }
                } footer: { Text(tr("Даты и окна самого iPhone сменят язык, когда вы заново откроете приложение.")) }
                Section(tr("Синхронизация")) {
                    NavigationLink { PhotoUploadSettings() } label: {
                        LabeledContent(tr("Автозагрузка фото"), value: uploader.isEnabled ? tr("Включена") : tr("Выключена"))
                    }
                    NavigationLink { ContactsBackupView() } label: { LabeledContent(tr("Копия контактов"), value: session.contacts.isEnabled ? tr("Включена") : tr("Выключена")) }
                    NavigationLink { PhotoTextSettings() } label: { LabeledContent(tr("Текст на снимках"), value: settings.readsPhotoText ? tr("Включён") : tr("Выключен")) }
                    Toggle(tr("Только по Wi‑Fi"), isOn: $settings.wifiOnly)
                }
                Section {
                    Toggle(tr("Снимки камеры сохранять в «Фото»"), isOn: $settings.savesToCameraRoll)
                    if PhoneFiles.isBuiltIn { PhoneFilesToggle() }
                    Toggle(tr("Уведомления сервера"), isOn: Binding(get: { settings.notifies }, set: setNotifies))
                    Toggle(tr("Закрывать на Face ID"), isOn: Binding(get: { settings.lockEnabled }, set: setLock))
                    Button { Cache.clear(); cacheSize = 0 } label: {
                        LabeledContent(tr("Очистить скачанное для просмотра"), value: cacheSize?.bytes ?? "…")
                    }
                    NavigationLink(value: FilesRoute.journal) { Text(tr("Журнал ошибок")) }
                } header: { Text(tr("Этот iPhone")) } footer: { Text(tr("Приложение проверяет уведомления само, когда iPhone его разбудит, поэтому они приходят с задержкой. Папки синхронизации и файлы «Без интернета» очистка не трогает.")) }
                Section {
                    Button(tr("Выйти"), role: .destructive) { leaving = true }
                        .confirmationDialog(tr("Выйти из аккаунта?"), isPresented: $leaving, titleVisibility: .visible) {
                            Button(tr("Выйти"), role: .destructive) { Task { await app.signOut() } }
                            Button(tr("Отменить"), role: .cancel) {}
                        } message: { Text(tr("Файлы из папок синхронизации останутся на iPhone.")) }
                } footer: {
                    Text(tr("Nextcloud Sync \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")\nНеофициальное приложение для серверов Nextcloud. Не связано с компанией Nextcloud GmbH."))
                        .padding(.top, 8)
                }
            }
            .navigationTitle(tr("Аккаунт"))
            .navigationDestination(for: FilesRoute.self) { route in
                switch route {
                case .hidden(""): HiddenFoldersView(push: { path.append($0) })
                case .hidden(let folder): if hidden.isOpen { FolderView(path: folder, revealsHidden: true, push: { path.append($0) }) }
                default: FilesDestination(route: route, push: { path.append($0) })
                }
            }
            // Вышли со страницы или свернули приложение: снова нужен пин-код.
            .onChange(of: path.isEmpty) { _, empty in if empty { hidden.lock() } }
            .onChange(of: hidden.isOpen) { _, open in if !open { path = Array(path.prefix(1)) } }
            .task { cacheSize = await Cache.size() }
            .task { status = try? await session.client.userStatus() }
            .onAppear { Task { await session.refreshStorage() } }
            .refreshable { await session.refreshStorage() }
            .sheet(isPresented: $adding) {
                LoginView().overlay(alignment: .topTrailing) { Button(tr("Отменить")) { adding = false }.padding(20) }
            }
        }
    }

    private func setNotifies(_ on: Bool) {
        settings.notifies = on
        guard on else { return }
        Task {
            let allowed = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
            if !allowed {
                settings.notifies = false
                app.message = tr("iPhone не разрешил уведомления. Их можно включить в настройках iPhone.")
            }
        }
    }

    private func setLock(_ on: Bool) {
        if on, !LockScreen.canAuthenticate() {
            app.message = tr("Сначала включите код-пароль или Face ID в настройках iPhone.")
            return
        }
        settings.lockEnabled = on
    }
}
