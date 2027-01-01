import BackgroundTasks
import QuickLook
import SwiftUI

@main
struct TuchkaApp: App {
    static let refreshID = "app.nextcloudsync.ios.refresh"
    @State private var app = AppModel()
    @State private var settings = AppSettings.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .environment(settings)
                .tint(settings.accent.tint)
                .preferredColorScheme(settings.appearance.scheme)
                .onOpenURL { url in if url.host() == "scan", app.session != nil { app.scanFolder = .init(path: "") } }
        }
        .onChange(of: phase, initial: true) { _, new in
            LockScreen.shared.phaseChanged(new)
            switch new {
            case .active: app.becameActive()
            case .background:
                app.wentToBackground()
                Self.scheduleRefresh()
            default: break
            }
        }
        .backgroundTask(.appRefresh(Self.refreshID)) {
            await Self.scheduleRefresh()
            await app.backgroundRefresh()
        }
        .backgroundTask(.urlSession(BackgroundUploads.identifier)) {
            // Само обращение подключает делегата, и iOS отдаёт ему результаты.
            _ = await BackgroundUploads.shared.pendingAssets()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Когда именно разбудить приложение, решает iOS: чаще всего ночью и на зарядке.
    @MainActor static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 20 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(AppSettings.self) private var settings
    @State private var tab = Tab.initial

    enum Tab: String {
        case files, photos, folders, me
        static var initial: Tab {
            #if DEBUG
            if let name = UserDefaults.standard.string(forKey: "tuchkaTab"), let tab = Tab(rawValue: name) { return tab }
            #endif
            return .files
        }
    }

    var body: some View {
        @Bindable var app = app
        Group {
            if let session = app.session {
                TabView(selection: $tab) {
                    FilesTab().modifier(TransferBar()).tabItem { Label(tr("Файлы"), systemImage: "folder.fill") }.tag(Tab.files)
                    PhotosTab().modifier(TransferBar()).tabItem { Label(tr("Фото"), systemImage: "photo.on.rectangle") }.tag(Tab.photos)
                    FoldersTab().modifier(TransferBar()).tabItem { Label(tr("Папки"), systemImage: "arrow.triangle.2.circlepath") }.tag(Tab.folders)
                    SettingsTab().modifier(TransferBar()).badge(session.notices.items.count).tabItem { Label(tr("Аккаунт"), systemImage: "person.crop.circle") }.tag(Tab.me)
                }
                // Раньше окружения: окна, открытые отсюда, тоже должны видеть сессию.
                .modifier(SessionPresentations(session: session))
                .environment(session)
                .environment(session.photos)
                .environment(session.sync)
                .environment(session.uploads)
                .environment(session.opener)
                .environment(session.hidden)
                .environment(session.documents)
                .environment(session.offline)
                .environment(session.notices)
                .id(session.account.id + settings.language.rawValue)
            } else {
                LoginView().id(settings.language)
            }
        }
        .alert(tr("Не получилось"), isPresented: Binding(get: { app.message != nil }, set: { if !$0 { app.message = nil } })) {
            Button(tr("Понятно"), role: .cancel) {}
        } message: { Text(app.message ?? "") }
    }
}

/// Просмотр файла, окно «Поделиться» и ход скачивания: одни на все вкладки.
private struct SessionPresentations: ViewModifier {
    @Bindable var session: Session
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        @Bindable var app = app
        @Bindable var opener = session.opener
        @Bindable var hidden = session.hidden
        @Bindable var documents = session.documents
        content
            .quickLookPreview($opener.preview)
            .sheet(item: $opener.share) { ShareSheet(items: $0.urls).presentationDetents([.medium, .large]) }
            .sheet(item: $opener.archive) { ArchiveView(show: $0) }
            .sheet(item: $session.details) { DetailsView(item: $0.item, page: $0.page) }
            .sheet(item: $hidden.pending) { _ in PINSetup() }
            .fullScreenCover(item: $app.scanFolder) { folder in
                ScannerOrNote { file in
                    app.scanFolder = nil
                    if let file { session.uploads.add(captured: file, to: folder.path) }
                }
            }
            .fullScreenCover(item: $opener.film) { FilmView(film: $0) }
            .fullScreenCover(item: $opener.photo) { PhotoViewer(show: $0) }
            .fullScreenCover(item: $documents.current, onDismiss: session.touch) { EditorView(document: $0) }
            .overlay {
                if let name = opener.loadingName {
                    VStack(spacing: 14) {
                        ProgressRing(value: opener.progress).frame(width: 54, height: 54)
                        Text(name).font(.subheadline).lineLimit(2).multilineTextAlignment(.center)
                        Button(tr("Отменить")) { opener.cancel() }.font(.subheadline.weight(.semibold))
                    }
                    .padding(22)
                    .frame(width: 230)
                    .background(.regularMaterial, in: .rect(cornerRadius: 26))
                    .shadow(color: .black.opacity(0.15), radius: 24, y: 8)
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: opener.loadingName)
    }
}

/// Сканер по команде Siri.
private struct ScannerOrNote: View {
    let done: (URL?) -> Void

    var body: some View {
        if ScannerView.isAvailable { ScannerView(done: done).ignoresSafeArea() }
        else {
            ContentUnavailableView {
                Label(tr("Сканер недоступен"), systemImage: "doc.viewfinder")
            } description: { Text(tr("На этом устройстве нет подходящей камеры.")) } actions: { Button(tr("Закрыть")) { done(nil) } }
        }
    }
}
