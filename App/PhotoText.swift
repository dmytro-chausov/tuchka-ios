import CloudCore
import SwiftUI
import Vision

/// Текст на снимках: распознаёт сам iPhone, на сервер и в интернет он не уходит.
@MainActor @Observable
final class PhotoText {
    private struct State: Codable {
        /// Уже просмотренные снимки и их версии.
        var seen: [String: String] = [:]
        var found: [Entry] = []
    }

    struct Entry: Codable { let item: RemoteItem; let text: String }

    private var state: State
    private(set) var running = false
    private(set) var checked = 0
    private(set) var problem: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    private let client: CloudClient
    private let file: URL

    init(client: CloudClient, folder: URL) {
        self.client = client
        file = folder.appending(path: "phototext.json")
        state = (try? JSONDecoder().decode(State.self, from: Data(contentsOf: file))) ?? State()
    }

    var seenCount: Int { state.seen.count }

    /// Снимки, где есть все слова запроса.
    func search(_ query: String) -> [RemoteItem] {
        let words = query.split(separator: " ")
        guard query.count > 1, !words.isEmpty else { return [] }
        return state.found.filter { entry in words.allSatisfy { entry.text.localizedStandardContains($0) } }.map(\.item)
    }

    func start(automatic: Bool = false) {
        guard AppSettings.shared.readsPhotoText, task == nil else { return }
        problem = nil
        task = Task {
            defer { task = nil; running = false; save() }
            if automatic, await !NetworkState.shared.allowsAutomaticTransfer(wifiOnly: AppSettings.shared.wifiOnly) { return }
            running = true
            checked = 0
            do {
                let feed = MediaFeed(client: client, folders: AppSettings.shared.photoFolders[client.account.id] ?? [])
                while !Task.isCancelled {
                    let page = try await feed.next()
                    for item in page where item.contentType.hasPrefix("image/") && state.seen[item.id] != item.etag {
                        // В фоне iOS всё равно остановит распознавание.
                        guard !Task.isCancelled, AppSettings.shared.readsPhotoText else { return }
                        try await read(item)
                        if checked % 50 == 0 { save() }
                    }
                    if page.count < 200 { break }
                }
            } catch { if !error.isCancellation { problem = error.russian } }
        }
    }

    func stop() { task?.cancel() }

    func forget() {
        stop()
        state = State()
        save()
    }

    private func read(_ item: RemoteItem) async throws {
        checked += 1
        let data: Data
        do { data = try await client.preview(fileID: item.fileID, size: 1600) }
        catch let error as CloudError where error != .unauthorized && error != .maintenance {
            // Миниатюры сервер не сделал: второй раз не пробуем, пока файл не изменится.
            state.seen[item.id] = item.etag
            return
        }
        let text = await Task.detached(priority: .utility) { Self.recognize(data) }.value
        state.seen[item.id] = item.etag
        state.found.removeAll { $0.item.id == item.id }
        if !text.isEmpty { state.found.append(Entry(item: item, text: text)) }
    }

    nonisolated private static func recognize(_ data: Data) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let known = (try? request.supportedRecognitionLanguages()) ?? []
        request.recognitionLanguages = ["ru-RU", "uk-UA", "en-US"].filter(known.contains)
        try? VNImageRequestHandler(data: data).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first }.filter { $0.confidence > 0.3 }.map(\.string).joined(separator: " ")
    }

    private func save() { try? JSONEncoder().encode(state).write(to: file, options: .atomic) }
}

struct PhotoTextSettings: View {
    @Environment(Session.self) private var session
    @Environment(AppSettings.self) private var settings

    var body: some View {
        let reader = session.photoText
        Form {
            Section {
                Toggle(tr("Искать текст на снимках"), isOn: Binding(get: { settings.readsPhotoText }, set: {
                    settings.readsPhotoText = $0
                    if $0 { reader.start() } else { reader.stop() }
                }))
            } footer: { Text(tr("Текст распознаёт сам iPhone, никуда он не отправляется. Потом чек или документ можно найти в «Поиске» по словам на снимке. Просматриваются папки, выбранные для «Фото».")) }
            if settings.readsPhotoText {
                Section {
                    LabeledContent(tr("Просмотрено снимков"), value: reader.seenCount.formatted())
                    if reader.running { HStack { Text(tr("Просматриваю")); Spacer(); ProgressView() } } else { Button(tr("Проверить новые")) { reader.start() } }
                    if let problem = reader.problem { Text(problem).foregroundStyle(.secondary) }
                    Button(tr("Стереть распознанное"), role: .destructive) { settings.readsPhotoText = false; reader.forget() }
                } footer: { Text(tr("Первый раз это долго и расходует батарею. Работает, пока приложение открыто, и продолжает с того же места.")) }
            }
        }
        .navigationTitle(tr("Текст на снимках"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
