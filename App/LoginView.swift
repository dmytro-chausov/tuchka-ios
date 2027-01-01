import CloudCore
import SafariServices
import SwiftUI

struct LoginView: View {
    @Environment(AppModel.self) private var app
    @Environment(AppSettings.self) private var settings
    @State private var address = ""
    @State private var busy = false
    @State private var error: String?
    @State private var page: SharedURL?
    @State private var certificate: Data?
    @State private var work: Task<Void, Never>?
    @State private var plainServer: URL?
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Image(systemName: "cloud.fill").font(.system(size: 58)).foregroundStyle(
                    LinearGradient(colors: [settings.accent.top, settings.accent.bottom], startPoint: .top, endPoint: .bottom))
                    .padding(.bottom, 20)
                    .accessibilityHidden(true)
                Text("Nextcloud Sync").font(.system(size: 40, weight: .heavy))
                Text(tr("Ваши файлы и фото на вашем сервере")).font(.title3).foregroundStyle(.secondary).padding(.top, 4)

                Text(tr("Адрес сервера")).font(.subheadline.weight(.semibold)).padding(.top, 44)
                TextField("cloud.example.com", text: $address)
                    .keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.go).focused($focused).onSubmit(begin)
                    .font(.title3).padding(16)
                    .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 16))
                    .padding(.top, 8)
                if let error {
                    Label(error, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(.red).padding(.top, 12)
                }
                Button(action: begin) {
                    Group { if busy { ProgressView().tint(.white) } else { Text(tr("Продолжить")) } }
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                .disabled(busy || address.trimmingCharacters(in: .whitespaces).isEmpty)
                .padding(.top, 20)
                Text(tr("Пароль вы введёте на странице своего сервера. Приложение его не видит и получает отдельный ключ, который можно отозвать."))
                    .font(.footnote).foregroundStyle(.secondary).padding(.top, 16)
            }
            .frame(maxWidth: 460, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 70)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .sheet(item: $page, onDismiss: cancel) { SafariPage(url: $0.urls[0]).ignoresSafeArea() }
        .alert(tr("Соединение без защиты"), isPresented: Binding(get: { plainServer != nil }, set: { if !$0 { plainServer = nil } }), presenting: plainServer) { server in
            Button(tr("Всё равно войти")) { connect(server) }
            Button(tr("Отменить"), role: .cancel) {}
        } message: { _ in Text(tr("Адрес начинается с http://. Файлы и пароль сможет увидеть любой в той же сети. Годится только для домашнего сервера.")) }
        .alert(tr("Сервер с собственным сертификатом"), isPresented: Binding(get: { certificate != nil }, set: { if !$0 { certificate = nil } }), presenting: certificate) { sha in
            Button(tr("Доверять этому серверу")) { if let server = try? LoginFlow.normalize(address: address) { connect(server, trusting: sha) } }
            Button(tr("Отменить"), role: .cancel) {}
        } message: { sha in
            Text(tr("iPhone не может проверить этот сервер. Соглашайтесь, только если это ваш сервер. Отпечаток SHA-256:\n\n")
                 + sha.map { String(format: "%02X", $0) }.joined(separator: " "))
        }
    }

    private func begin() {
        focused = false
        error = nil
        do {
            let server = try LoginFlow.normalize(address: address)
            if server.scheme == "http" { plainServer = server } else { connect(server) }
        } catch { self.error = error.russian }
    }

    private func connect(_ server: URL, trusting sha: Data? = nil) {
        busy = true
        error = nil
        work = Task {
            defer { busy = false }
            do {
                let flow = LoginFlow(userAgent: AppModel.userAgent, trustedCertificate: sha)
                let ticket = try await flow.start(server: server)
                page = SharedURL(url: ticket.loginPage)
                let credentials = try await flow.wait(for: ticket)
                var account = Account(server: ticket.server, loginName: credentials.loginName, userID: credentials.loginName,
                                      displayName: credentials.loginName, trustedCertificate: sha)
                let info = try await CloudClient(account: account, password: credentials.appPassword, userAgent: AppModel.userAgent).userInfo()
                account.userID = info.id
                account.displayName = info.displayName
                try app.signIn(account, password: credentials.appPassword)
                page = nil
            } catch CloudError.untrustedCertificate(let sha) {
                page = nil
                certificate = sha
            } catch {
                page = nil
                if !error.isCancellation { self.error = error.russian }
            }
        }
    }

    /// Окно закрыли раньше, чем сервер подтвердил вход. Даём пару секунд: человек мог нажать «Готово» сразу после подтверждения.
    private func cancel() {
        guard busy else { return }
        let current = work
        Task {
            try? await Task.sleep(for: .seconds(3))
            if page == nil { current?.cancel() }
        }
    }
}

private struct SafariPage: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
