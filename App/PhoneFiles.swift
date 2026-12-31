import FileProvider
import SwiftUI

/// Nextcloud внутри приложения «Файлы» на iPhone.
@MainActor
enum PhoneFiles {
    private static let domain = NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("cloud"), displayName: "Мои файлы")
    private static let key = "phoneFiles"

    /// В сборке для TestFlight этой части пока нет: Apple требует для неё общую группу.
    static let isBuiltIn = Bundle.main.builtInPlugInsURL.map { FileManager.default.fileExists(atPath: $0.appending(path: "TuchkaFiles.appex").path) } ?? false

    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }

    static func turnOn() async throws {
        try await NSFileProviderManager.add(domain)
        UserDefaults.standard.set(true, forKey: key)
    }

    static func turnOff() async {
        guard isOn else { return }
        try? await NSFileProviderManager.remove(domain)
        UserDefaults.standard.set(false, forKey: key)
    }

    /// На сервере что-то изменили из приложения: «Файлы» пусть перечитают открытое.
    static func refresh() {
        guard isOn, let manager = NSFileProviderManager(for: domain) else { return }
        manager.signalEnumerator(for: .workingSet) { _ in }
        manager.signalEnumerator(for: .rootContainer) { _ in }
    }
}

struct PhoneFilesToggle: View {
    @Environment(AppModel.self) private var app
    @Environment(HiddenFolders.self) private var hidden
    @State private var on = PhoneFiles.isOn
    @State private var busy = false

    var body: some View {
        Toggle("Показывать в «Файлах» iPhone", isOn: Binding(get: { on }, set: change)).disabled(busy)
    }

    private func change(_ new: Bool) {
        on = new
        busy = true
        Task {
            defer { busy = false }
            guard new else { return await PhoneFiles.turnOff() }
            app.session?.tellExtensions()
            do { try await PhoneFiles.turnOn() } catch {
                on = false
                Journal.shared.write("Файлы iPhone", error)
                app.message = "iPhone не подключил сервер к «Файлам». Причина записана в журнал ошибок."
            }
        }
    }
}
