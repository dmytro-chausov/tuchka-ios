import CloudCore
import Photos
import SwiftUI

/// Находит на iPhone снимки, которые точно лежат на сервере, и предлагает удалить их с телефона.
@MainActor @Observable
final class PhoneCleaner {
    struct Found {
        var assets: [String: Date?] = [:]
        var bytes: Int64 = 0
        /// Не нашлись на сервере.
        var missing = 0
        /// Оригинал только в iCloud, места на телефоне почти не занимает.
        var cloudOnly = 0
    }

    private(set) var found: Found?
    private(set) var running = false
    private(set) var progress = 0.0
    private(set) var problem: String?
    private(set) var deleted: Int?

    func check(_ client: CloudClient, olderThan days: Int, keepsFavorites: Bool) async {
        found = nil
        problem = nil
        deleted = nil
        let access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard access == .authorized || access == .limited else { return problem = tr("Нет доступа к фото. Его можно дать в настройках iPhone.") }
        running = true
        progress = 0
        defer { running = false }
        do {
            var onServer: [Int64: [RemoteItem]] = [:]
            let feed = MediaFeed(client: client, folders: [])
            while true {
                let page = try await feed.next(1000)
                for item in page { onServer[item.size, default: []].append(item) }
                try Task.checkCancellation()
                if page.count < 1000 { break }
            }
            var result = Found()
            let assets = Self.candidates(olderThan: days, keepsFavorites: keepsFavorites)
            for (index, asset) in assets.enumerated() {
                try Task.checkCancellation()
                switch try await examine(asset, onServer, client) {
                case .safe(let bytes):
                    result.assets[asset.localIdentifier] = asset.modificationDate
                    result.bytes += bytes
                case .missing: result.missing += 1
                case .cloudOnly: result.cloudOnly += 1
                }
                progress = Double(index + 1) / Double(assets.count)
            }
            found = result
        } catch { if !error.isCancellation { problem = error.russian } }
    }

    private static func candidates(olderThan days: Int, keepsFavorites: Bool) -> [PHAsset] {
        let options = PHFetchOptions()
        let limit = Calendar.current.date(byAdding: .day, value: -days, to: .now) ?? .now
        options.predicate = NSPredicate(format: "creationDate < %@", limit as NSDate)
        let all = PHAsset.fetchAssets(with: options)
        return all.objects(at: IndexSet(integersIn: 0..<all.count)).filter { !(keepsFavorites && $0.isFavorite) }
    }

    private enum Verdict { case safe(Int64), missing, cloudOnly }

    /// Снимок можно удалить, только если на сервере есть каждая его часть: фото, видео Live Photo и правки.
    private func examine(_ asset: PHAsset, _ onServer: [Int64: [RemoteItem]], _ client: CloudClient) async throws -> Verdict {
        let parts = PHAssetResource.assetResources(for: asset)
            .filter { [.photo, .video, .pairedVideo, .fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo, .alternatePhoto].contains($0.type) }
        guard !parts.isEmpty else { return .missing }
        var bytes: Int64 = 0
        for part in parts {
            let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = false
            do { try await PHAssetResourceManager.default().writeData(for: part, toFile: file, options: options) }
            catch { return .cloudOnly }
            let size = ((try FileManager.default.attributesOfItem(atPath: file.path))[.size] as? NSNumber)?.int64Value ?? 0
            var same = false
            for item in onServer[size] ?? [] where try await client.isSame(file, as: item) { same = true; break }
            guard same else { return .missing }
            bytes += size
        }
        return .safe(bytes)
    }

    func reset() { found = nil; deleted = nil }

    /// iPhone сам спрашивает подтверждение.
    func delete() async {
        guard let found else { return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(found.assets.keys), options: nil)
        // Снимок, который успели изменить после проверки, не трогаем.
        let same = assets.objects(at: IndexSet(integersIn: 0..<assets.count)).filter { found.assets[$0.localIdentifier] == .some($0.modificationDate) }
        guard !same.isEmpty else { return self.found = nil }
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(same as NSArray) }
            deleted = same.count
            self.found = nil
        } catch {} // Человек передумал: найденное остаётся на экране.
    }
}

struct PhoneCleanerView: View {
    @Environment(Session.self) private var session
    @State private var cleaner = PhoneCleaner()
    @State private var task: Task<Void, Never>?
    @AppStorage("cleanerDays") private var days = 30
    @AppStorage("cleanerFavorites") private var keepsFavorites = true

    var body: some View {
        Form {
            Section {
                Picker(tr("Оставить на iPhone"), selection: $days) {
                    Text(tr("Ничего")).tag(0)
                    Text(tr("Последние 30 дней")).tag(30)
                    Text(tr("Последние 3 месяца")).tag(90)
                    Text(tr("Последний год")).tag(365)
                }
                Toggle(tr("Не трогать избранное"), isOn: $keepsFavorites)
            } footer: {
                Text(tr("Приложение сравнит каждый снимок с файлом на сервере и предложит удалить только те, что там есть. Снимки в JPEG, переделанные при отправке, оно не узнает и оставит."))
            }
            .disabled(cleaner.running)
            if cleaner.running {
                Section {
                    ProgressView(value: cleaner.progress) { Text(tr("Сверяю с сервером")) }
                    Button(tr("Остановить")) { task?.cancel() }
                }
            } else if let found = cleaner.found { result(found) } else {
                Section {
                    Button(tr("Проверить")) { task = Task { await cleaner.check(session.client, olderThan: days, keepsFavorites: keepsFavorites) } }
                    if let problem = cleaner.problem { Text(problem).foregroundStyle(.secondary) }
                    if let count = cleaner.deleted { Text(tr("Удалено: \(plural(count, tr("снимок"), tr("снимка"), tr("снимков"))). Место освободится, когда очистятся «Недавно удалённые».")).foregroundStyle(.secondary) }
                }
            }
        }
        .navigationTitle(tr("Освободить iPhone"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: days) { cleaner.reset() }
        .onChange(of: keepsFavorites) { cleaner.reset() }
        .onDisappear { task?.cancel() }
    }

    private func result(_ found: PhoneCleaner.Found) -> some View {
        Section {
            LabeledContent(tr("Есть на сервере"), value: found.assets.count.formatted())
            LabeledContent(tr("Можно освободить"), value: found.bytes.bytes)
            if found.missing > 0 { LabeledContent(tr("Нет на сервере, останутся"), value: found.missing.formatted()) }
            if found.cloudOnly > 0 { LabeledContent(tr("Только в iCloud, останутся"), value: found.cloudOnly.formatted()) }
            if !found.assets.isEmpty { Button(tr("Удалить с iPhone"), role: .destructive) { Task { await cleaner.delete() } } }
            Button(tr("Проверить заново")) { cleaner.reset() }
        } footer: {
            Text(tr("iPhone ещё раз спросит подтверждение. Снимки 30 дней лежат в «Недавно удалённых». Если включены Фото iCloud, они исчезнут и там."))
        }
    }
}
