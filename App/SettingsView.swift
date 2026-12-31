import CloudCore
import SwiftUI

struct SettingsTab: View {
    @Environment(AppModel.self) private var app
    @Environment(Session.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(PhotoUploader.self) private var uploader
    @State private var cacheSize: Int64?
    @State private var leaving = false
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
                    if let storage = settings.storage {
                        LabeledContent("Занято", value: storage.total.map { "\(storage.used.bytes) из \($0.bytes)" } ?? storage.used.bytes)
                    }
                }
                Section {
                    ForEach([CollectionView.Kind.recent, .favorites, .sharedWithMe, .sharedByMe], id: \.self) { kind in
                        NavigationLink(value: FilesRoute.collection(kind)) { Label(kind.title, systemImage: kind.symbol) }
                    }
                    NavigationLink(value: FilesRoute.offline) { Label("Без интернета", systemImage: "arrow.down.circle") }
                    NavigationLink(value: FilesRoute.trash) { Label("Корзина", systemImage: "trash") }
                    NavigationLink(value: FilesRoute.hidden("")) { Label("Скрытые папки", systemImage: "eye.slash") }
                }
                Section("Цвет") {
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
                    Picker("Тема", selection: $settings.appearance) {
                        ForEach(AppSettings.Appearance.allCases) { Text($0.title).tag($0) }
                    }
                }
                Section("Синхронизация") {
                    NavigationLink { PhotoUploadSettings() } label: {
                        LabeledContent("Автозагрузка фото", value: uploader.isEnabled ? "Включена" : "Выключена")
                    }
                    Toggle("Только по Wi‑Fi", isOn: $settings.wifiOnly)
                }
                Section {
                    Toggle("Снимки камеры сохранять в «Фото»", isOn: $settings.savesToCameraRoll)
                    Toggle("Закрывать на Face ID", isOn: Binding(get: { settings.lockEnabled }, set: setLock))
                    Button { Cache.clear(); cacheSize = 0 } label: {
                        LabeledContent("Очистить скачанное для просмотра", value: cacheSize?.bytes ?? "…")
                    }
                } header: { Text("Этот iPhone") } footer: { Text("Папки синхронизации и файлы «Без интернета» очистка не трогает.") }
                Section {
                    Button("Выйти", role: .destructive) { leaving = true }
                        .confirmationDialog("Выйти из аккаунта?", isPresented: $leaving, titleVisibility: .visible) {
                            Button("Выйти", role: .destructive) { Task { await app.signOut() } }
                            Button("Отменить", role: .cancel) {}
                        } message: { Text("Файлы из папок синхронизации останутся на iPhone.") }
                } footer: {
                    Text("Nextcloud Sync \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")\nНеофициальное приложение для серверов Nextcloud. Не связано с компанией Nextcloud GmbH.")
                        .padding(.top, 8)
                }
            }
            .navigationTitle("Я")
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
        }
    }

    private func setLock(_ on: Bool) {
        if on, !LockScreen.canAuthenticate() {
            app.message = "Сначала включите код-пароль или Face ID в настройках iPhone."
            return
        }
        settings.lockEnabled = on
    }
}
