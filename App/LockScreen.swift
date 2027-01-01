import LocalAuthentication
import SwiftUI
import UIKit

/// Замок живёт в отдельном окне, чтобы закрывать и открытые поверх листы, и просмотр файлов.
@MainActor
final class LockScreen {
    static let shared = LockScreen()
    private var window: UIWindow?
    private var locked = AppSettings.shared.lockEnabled
    private var asking = false
    /// Открыты скрытые папки: прячем их от снимка в списке приложений, даже если замок выключен.
    var concealsContent = false

    static func canAuthenticate() -> Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }

    func phaseChanged(_ phase: ScenePhase) {
        guard AppSettings.shared.lockEnabled else {
            locked = false
            if concealsContent, phase != .active { show() } else if phase == .active { hide() }
            return
        }
        switch phase {
        case .background:
            locked = true
            show()
        case .inactive: show()
        case .active:
            if locked { show(); unlock() } else { hide() }
        @unknown default: break
        }
    }

    func unlock() {
        guard !asking else { return }
        asking = true
        Task {
            defer { asking = false }
            let ok = (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: tr("Откройте свои файлы"))) ?? false
            // Если код-пароль с телефона убрали, проверять нечем: не запираем человека снаружи.
            if ok || !Self.canAuthenticate() { locked = false; hide() }
        }
    }

    private func show() {
        guard window == nil, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: LockView().tint(AppSettings.shared.accent.tint))
        window.isHidden = false
        self.window = window
    }

    private func hide() {
        window?.isHidden = true
        window = nil
    }
}

private struct LockView: View {
    var body: some View {
        VStack(spacing: 22) {
            Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.tint)
            Button(tr("Открыть")) { LockScreen.shared.unlock() }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}
