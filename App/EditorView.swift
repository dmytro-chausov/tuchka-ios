import CloudCore
import CryptoKit
import SwiftUI
import WebKit

/// Документ, открытый в редакторе на сервере.
struct OpenDocument: Identifiable {
    let id = UUID()
    let path: String
    let editor: OnlineEditors.Editor
    /// Для только что созданного документа сервер уже дал адрес, он одноразовый.
    var page: URL?
}

@MainActor @Observable
final class Documents {
    private(set) var editors = OnlineEditors()
    var current: OpenDocument?
    @ObservationIgnored var failed: (Error) -> Void = { _ in }
    @ObservationIgnored private var asked = false
    private let client: CloudClient

    init(client: CloudClient) { self.client = client }

    func load() async {
        guard !asked else { return }
        // На сервере без редакторов этого адреса может не быть, это не ошибка.
        if let editors = try? await client.editors() {
            self.editors = editors
            asked = true
        }
    }

    struct Kind: Identifiable {
        let creator: OnlineEditors.Creator
        let title: String
        let symbol: String
        let fileName: String
        var id: String { creator.id }
    }

    var kinds: [Kind] {
        let known: [(String, String, String, String)] = [
            ("docx", tr("Документ Word"), "doc.text", tr("Документ")), ("xlsx", tr("Таблица Excel"), "tablecells", tr("Таблица")),
            ("pptx", tr("Презентация"), "rectangle.on.rectangle.angled", tr("Презентация")), ("md", tr("Заметка"), "note.text", tr("Заметка")),
        ]
        return known.compactMap { ext, title, symbol, name in
            editors.creators.first { $0.extension == ext }.map { Kind(creator: $0, title: title, symbol: symbol, fileName: name) }
        }
    }

    func editor(for item: RemoteItem) -> OnlineEditors.Editor? { item.isFolder ? nil : editors.editor(for: item.contentType) }

    /// Документы, таблицы и презентации открываются сразу в редакторе, остальное в быстром просмотре.
    func opensInEditor(_ item: RemoteItem) -> Bool {
        let ext = (item.name as NSString).pathExtension.lowercased()
        return ["docx", "xlsx", "pptx", "doc", "xls", "ppt", "odt", "ods", "odp"].contains(ext) && editor(for: item) != nil
    }

    func open(_ item: RemoteItem) {
        if let editor = editor(for: item) { current = OpenDocument(path: item.path, editor: editor) }
    }

    func create(_ kind: Kind, named typed: String, in folder: String) async {
        let ext = "." + kind.creator.extension
        var base = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.lowercased().hasSuffix(ext) { base.removeLast(ext.count) }
        if base.isEmpty { base = kind.fileName }
        guard RemotePath.isSafeName(base + ext), let editor = editors.editors.first(where: { $0.id == kind.creator.editor }) else {
            return failed(CloudError.badResponse)
        }
        do {
            let taken = Set(try await client.list(folder).children.map { $0.name.lowercased() })
            var name = base + ext, number = 2
            while taken.contains(name.lowercased()) {
                name = "\(base) (\(number))\(ext)"
                number += 1
            }
            let path = RemotePath.join(folder, name)
            let page = try await client.createDocument(path, with: kind.creator)
            current = OpenDocument(path: path, editor: editor, page: page)
        } catch { failed(error) }
    }
}

struct EditorView: View {
    @Environment(Session.self) private var session
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    let document: OpenDocument
    @State private var page: URL?
    @State private var loading = true
    @State private var problem: String?
    @State private var used = false

    var body: some View {
        NavigationStack {
            Group {
                if let page {
                    EditorPage(url: page, desktop: settings.desktopEditor, trusted: session.account.trustedCertificate,
                               loaded: { loading = false }, failed: { problem = $0.russian; loading = false }, close: { dismiss() })
                        .id(page)
                        .ignoresSafeArea(.container, edges: .bottom)
                } else { Color.clear }
            }
            .overlay {
                if let problem {
                    ContentUnavailableView {
                        Label(tr("Документ не открылся"), systemImage: "doc.badge.ellipsis")
                    } description: { Text(problem) } actions: {
                        Button(tr("Повторить")) { Task { await load() } }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                    }
                    .background(Color(uiColor: .systemBackground))
                } else if loading { ProgressView() }
            }
            .navigationTitle(RemotePath.name(document.path))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(tr("Готово")) { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu(tr("Вид"), systemImage: settings.desktopEditor ? "desktopcomputer" : "iphone") {
                        Picker(tr("Вид"), selection: Binding(get: { settings.desktopEditor }, set: { settings.desktopEditor = $0; Task { await load() } })) {
                            Label(tr("Как на компьютере, с правкой"), systemImage: "desktopcomputer").tag(true)
                            Label(tr("Для телефона"), systemImage: "iphone").tag(false)
                        }
                    }
                }
            }
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .interactiveDismissDisabled()
        .task { await load() }
    }

    private func load() async {
        loading = true
        problem = nil
        if !used, let ready = document.page {
            used = true
            return page = ready
        }
        do { page = try await session.client.editingPage(document.path, editor: document.editor.id) } catch {
            problem = error.russian
            loading = false
        }
    }
}

private struct EditorPage: UIViewRepresentable {
    let url: URL
    let desktop: Bool
    let trusted: Data?
    let loaded: () -> Void
    let failed: (Error) -> Void
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.preferredContentMode = desktop ? .desktop : .mobile
        config.userContentController.add(Weak(context.coordinator), name: "DirectEditingMobileInterface")
        let view = WKWebView(frame: .zero, configuration: config)
        // Бесплатный ONLYOFFICE в телефонном виде только показывает документ, править даёт вид для компьютера.
        if desktop {
            view.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        }
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.parent = self }

    /// Обработчик сообщений держит объект сильно, иначе страница никогда не освободилась бы.
    private final class Weak: NSObject, WKScriptMessageHandler {
        weak var target: Coordinator?
        init(_ target: Coordinator) { self.target = target }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { target?.received(message.body) }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: EditorPage
        init(_ parent: EditorPage) { self.parent = parent }

        func received(_ body: Any) {
            let name = body as? String ?? (body as? [String: Any])?["MessageName"] as? String
            if name == "close" { parent.close() }
            if name == "loaded" { parent.loaded() }
        }

        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { parent.loaded() }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { report(error) }
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { report(error) }
        private func report(_ error: Error) { if (error as NSError).code != NSURLErrorCancelled { parent.failed(error) } }

        func webView(_ view: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard let trusted = parent.trusted, let trust = challenge.protectionSpace.serverTrust,
                  let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
                  Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)) == trusted else { return (.performDefaultHandling, nil) }
            return (.useCredential, URLCredential(trust: trust))
        }

        func webView(_ view: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url, ["http", "https"].contains(url.scheme) { UIApplication.shared.open(url) }
            return nil
        }
    }
}
