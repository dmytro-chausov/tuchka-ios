import AVKit
import CloudCore
import SwiftUI

/// Где остановились в прошлый раз.
enum WatchedPositions {
    private static let key = "positions"

    static func position(of id: String) -> Double? { (UserDefaults.standard.dictionary(forKey: key) as? [String: Double])?[id] }

    static func save(_ now: Double, of length: Double, for id: String) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        all[id] = nil
        // Досмотренное и короткое в следующий раз начнётся сначала.
        if length > 120, now > 10, now < length - 20 {
            if all.count >= 500, let any = all.keys.first { all[any] = nil }
            all[id] = now
        }
        UserDefaults.standard.set(all, forKey: key)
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
        Self.top?.present(controller, animated: true) {
            Task {
                if let saved = WatchedPositions.position(of: item.id) { await player.seek(to: CMTime(seconds: saved, preferredTimescale: 600)) }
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
        WatchedPositions.save(player.currentTime().seconds, of: length, for: item.id)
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
