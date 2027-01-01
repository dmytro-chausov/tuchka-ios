import AVKit
import CloudCore
import SwiftUI

/// Где остановились в прошлый раз.
@MainActor @Observable
final class Watched {
    static let shared = Watched()

    struct Entry: Codable, Identifiable {
        let item: RemoteItem
        let account: String
        var position: Double
        var length: Double
        var date: Date
        var id: String { account + "/" + item.id }
    }

    /// Недавние первыми.
    private(set) var entries: [Entry]
    @ObservationIgnored private let key = "watched"

    private init() {
        entries = UserDefaults.standard.data(forKey: "watched").flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    func position(of item: RemoteItem, _ account: String) -> Double? { entries.first { $0.item.id == item.id && $0.account == account }?.position }

    func save(_ now: Double, of length: Double, _ item: RemoteItem, _ account: String) {
        entries.removeAll { $0.item.id == item.id && $0.account == account }
        // Досмотренное и короткое в следующий раз начнётся сначала.
        if length > 120, now > 10, now < length - 20 {
            entries.insert(Entry(item: item, account: account, position: now, length: length, date: .now), at: 0)
            entries = Array(entries.prefix(200))
        }
        store()
    }

    func forget(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        store()
    }

    private func store() { UserDefaults.standard.set(try? JSONEncoder().encode(entries), forKey: key) }
}

/// Начатые фильмы над списком файлов.
struct ContinueWatching: View {
    @Environment(Session.self) private var session

    var body: some View {
        let entries = Watched.shared.entries
            .filter { $0.account == session.account.id && $0.length > 600 && session.hidden.visible([$0.item]).count == 1 }.prefix(10)
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(tr("Продолжить просмотр")).font(.headline).padding(.horizontal, 20)
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) { ForEach(entries) { card($0) } }.padding(.horizontal, 20)
                }
                .scrollIndicators(.hidden)
            }
            .padding(.bottom, 14)
        }
    }

    private func card(_ entry: Watched.Entry) -> some View {
        Button { session.opener.open(entry.item) } label: {
            VStack(alignment: .leading, spacing: 6) {
                PhotoCell(item: entry.item).frame(width: 150, height: 86).clipShape(.rect(cornerRadius: 12))
                ProgressView(value: min(entry.position / entry.length, 1)).frame(width: 150)
                Text((entry.item.name as NSString).deletingPathExtension).font(.footnote.weight(.semibold)).lineLimit(1).frame(width: 150, alignment: .leading)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contextMenu { Button(tr("Убрать отсюда"), systemImage: "xmark") { Watched.shared.forget(entry) } }
    }
}

/// Видео и музыка прямо с сервера: играет, пока докачивается. Умеет окошко поверх других программ и AirPlay.
@MainActor
final class StreamPlayer: NSObject {
    private var controller: AVPlayerViewController?
    private var item: RemoteItem?
    private var floating = false
    private let client: CloudClient

    init(client: CloudClient) { self.client = client }

    /// Проигрыватель Apple сам проверяет сертификат и подтверждённый вручную не примет, такой файл придётся скачать.
    func canStream(_ item: RemoteItem) -> Bool {
        client.account.trustedCertificate == nil && !item.isFolder && Self.plays(item)
    }

    private static func plays(_ item: RemoteItem) -> Bool {
        ["mp4", "m4v", "mov", "mp3", "m4a", "aac", "wav", "aif", "aiff", "flac"].contains((item.name as NSString).pathExtension.lowercased())
    }

    /// false, если проигрыватель этот файл не понимает.
    func prepare(_ item: RemoteItem) async throws -> AVURLAsset? {
        let request = client.fileRequest(item.path)
        guard let url = request.url, let password = request.value(forHTTPHeaderField: "Authorization") else { return nil }
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": password]])
        return try await asset.load(.isPlayable) ? asset : nil
    }

    func show(_ asset: AVURLAsset, _ item: RemoteItem) {
        close()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let playing = AVPlayerItem(asset: asset)
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = item.name as NSString
        title.extendedLanguageTag = "und"
        playing.externalMetadata = [title]
        let player = AVPlayer(playerItem: playing)
        let controller = AVPlayerViewController()
        controller.player = player
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        self.controller = controller
        self.item = item
        let saved = Watched.shared.position(of: item, client.account.id)
        Self.top?.present(controller, animated: true) {
            Task {
                if let saved { await player.seek(to: CMTime(seconds: saved, preferredTimescale: 600)) }
                player.play()
            }
        }
    }

    func close() {
        guard let controller else { return }
        remember()
        controller.player?.pause()
        controller.dismiss(animated: false)
        finish()
    }

    private func finish() {
        controller?.player?.replaceCurrentItem(with: nil)
        controller = nil
        item = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func remember() {
        guard let item, let player = controller?.player, let length = player.currentItem?.duration.seconds, length.isFinite else { return }
        Watched.shared.save(player.currentTime().seconds, of: length, item, client.account.id)
    }

    private static var top: UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
        var controller = scene?.keyWindow?.rootViewController
        while let next = controller?.presentedViewController { controller = next }
        return controller
    }
}

extension StreamPlayer: AVPlayerViewControllerDelegate {
    nonisolated func playerViewController(_ controller: AVPlayerViewController,
                                          willEndFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator) {
        MainActor.assumeIsolated {
            remember()
            coordinator.animate(alongsideTransition: nil) { context in
                MainActor.assumeIsolated { if !context.isCancelled, !self.floating { self.finish() } }
            }
        }
    }

    nonisolated func playerViewControllerWillStartPictureInPicture(_ controller: AVPlayerViewController) { MainActor.assumeIsolated { floating = true } }

    nonisolated func playerViewControllerDidStopPictureInPicture(_ controller: AVPlayerViewController) {
        MainActor.assumeIsolated {
            floating = false
            // Окошко закрыли крестиком, на весь экран видео не вернулось.
            if controller.presentingViewController == nil {
                remember()
                finish()
            }
        }
    }

    nonisolated func playerViewController(_ controller: AVPlayerViewController,
                                          restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            guard controller.presentingViewController == nil, let top = Self.top else { return done(true) }
            top.present(controller, animated: true) { done(true) }
        }
    }
}
