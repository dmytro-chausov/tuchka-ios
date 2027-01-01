import AppIntents
import CloudCore
import SwiftUI

/// Папка на сервере, которую можно назвать в команде.
struct FolderEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Папка"
    static let defaultQuery = FolderQuery()
    let id: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(id.isEmpty ? tr("Файлы") : RemotePath.name(id))") }
}

struct FolderQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [FolderEntity] { identifiers.map { FolderEntity(id: $0) } }

    @MainActor func suggestedEntities() async throws -> [FolderEntity] {
        guard let session = AppModel.current?.session else { return [] }
        let folders = try await session.client.list("").children.filter(\.isFolder)
        return session.hidden.visible(folders).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map { FolderEntity(id: $0.path) }
    }

    @MainActor func entities(matching string: String) async throws -> [FolderEntity] {
        guard let session = AppModel.current?.session else { return [] }
        return session.hidden.visible(try await session.client.search(string).filter(\.isFolder)).map { FolderEntity(id: $0.path) }
    }
}

private enum CommandProblem: Error, CustomLocalizedStringResourceConvertible {
    case signedOut
    var localizedStringResource: LocalizedStringResource { "Сначала войдите в приложение." }
}

struct ScanCommand: AppIntent {
    static let title: LocalizedStringResource = "Отсканировать документ"
    static let description = IntentDescription("Открывает сканер и кладёт PDF в папку на сервере.")
    static let openAppWhenRun = true
    @Parameter(title: "Папка") var folder: FolderEntity?

    @MainActor func perform() async throws -> some IntentResult {
        guard let app = AppModel.current, app.session != nil else { throw CommandProblem.signedOut }
        app.scanFolder = .init(path: folder?.id ?? "")
        return .result()
    }
}

struct UploadCommand: AppIntent {
    static let title: LocalizedStringResource = "Загрузить файлы"
    static let description = IntentDescription("Отправляет файлы в папку на сервере, не открывая приложение.")
    @Parameter(title: "Файлы") var files: [IntentFile]
    @Parameter(title: "Папка") var folder: FolderEntity?

    static var parameterSummary: some ParameterSummary { Summary("Загрузить \(\.$files) в \(\.$folder)") }

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let session = AppModel.current?.session else { throw CommandProblem.signedOut }
        for file in files {
            let place = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try file.data.write(to: place)
            defer { try? FileManager.default.removeItem(at: place) }
            let name = RemotePath.isSafeName(file.filename) ? file.filename : tr("Файл")
            try await session.client.uploadKeepingBoth(place, name: name, to: folder?.id ?? "")
        }
        session.touch()
        return .result(dialog: "Готово, на сервере.")
    }
}

struct SendPhotosCommand: AppIntent {
    static let title: LocalizedStringResource = "Отправить новые фото"
    static let description = IntentDescription("Запускает автозагрузку фото.")
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let session = AppModel.current?.session else { throw CommandProblem.signedOut }
        guard session.photos.isEnabled else { return .result(dialog: "Автозагрузка выключена. Включите её на вкладке «Фото».") }
        session.photos.start(manually: true)
        return .result(dialog: "Отправляю.")
    }
}

struct SiriCommands: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ScanCommand(), phrases: [
            "Отсканируй документ в \(.applicationName)",
            "Отсканируй документ в папку \(\.$folder) в \(.applicationName)",
        ], shortTitle: "Сканировать", systemImageName: "doc.viewfinder")
        AppShortcut(intent: SendPhotosCommand(), phrases: ["Отправь фото в \(.applicationName)", "Загрузи новые фото в \(.applicationName)"],
                    shortTitle: "Отправить фото", systemImageName: "photo.on.rectangle")
        AppShortcut(intent: UploadCommand(), phrases: ["Загрузи файл в \(.applicationName)"], shortTitle: "Загрузить файл", systemImageName: "square.and.arrow.up")
    }
}
