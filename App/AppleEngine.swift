import AVKit
import CloudCore
import SwiftUI

struct FilmTrack: Identifiable, Hashable {
    let id: Int
    let kind: String
    let title: String
}

/// Чем играет FilmView: проигрывателем Apple или MPV. Кнопки и жесты у них общие.
@MainActor
protocol PlayerEngine: AnyObject {
    var time: Double { get }
    var duration: Double { get }
    var paused: Bool { get }
    var buffering: Bool { get }
    var problem: String? { get }
    /// Не справился, пусть попробует MPV.
    var fallsBack: Bool { get }
    var tracks: [FilmTrack] { get }
    var audio: Int { get }
    /// 0 — выключены.
    var subtitles: Int { get }

    func toggle()
    func pause()
    func skip(_ seconds: Double)
    func seek(to seconds: Double)
    func setSpeed(_ speed: Double)
    func choose(_ track: FilmTrack)
    func hideSubtitles()
}

/// Проигрыватель Apple для MP4 и MOV: меньше расходует батарею, умеет окошко поверх других программ и AirPlay.
@MainActor @Observable
final class AppleEngine: NSObject, PlayerEngine {
    private(set) var time = 0.0
    private(set) var duration = 0.0
    private(set) var paused = false
    private(set) var buffering = true
    private(set) var problem: String?
    private(set) var fallsBack = false
    private(set) var tracks: [FilmTrack] = []
    private(set) var audio = 0
    private(set) var subtitles = 0
    private(set) var floats = false
    @ObservationIgnored let layer = AVPlayerLayer()
    @ObservationIgnored private let player = AVPlayer()
    @ObservationIgnored private var window: AVPictureInPictureController?
    @ObservationIgnored private var speed: Float = 1
    @ObservationIgnored private var groups: [String: AVMediaSelectionGroup] = [:]
    @ObservationIgnored private var watchers: [Any] = []
    @ObservationIgnored private var clock: Any?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var film: FileOpener.Film?
    @ObservationIgnored private var account = ""
    /// Видео ушло в окошко.
    @ObservationIgnored var started: (() -> Void)?
    /// Вернуть видео из окошка на весь экран.
    @ObservationIgnored var restore: (() -> Void)?
    /// Окошко закрыли.
    @ObservationIgnored var closed: (() -> Void)?

    static func plays(_ item: RemoteItem) -> Bool {
        !item.isFolder && ["mp4", "m4v", "mov"].contains((item.name as NSString).pathExtension.lowercased())
    }

    func start(_ film: FileOpener.Film, client: CloudClient) {
        guard self.film == nil else { return }
        self.film = film
        account = client.account.id
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        layer.player = player
        if AVPictureInPictureController.isPictureInPictureSupported() {
            window = AVPictureInPictureController(playerLayer: layer)
            window?.canStartPictureInPictureAutomaticallyFromInline = true
            window?.delegate = self
            floats = window != nil
        }
        watch()
        loading = Task {
            do {
                let asset: AVURLAsset
                if let file = film.file { asset = AVURLAsset(url: file) } else {
                    let request = client.fileRequest(film.item.path)
                    guard let url = request.url, let password = request.value(forHTTPHeaderField: "Authorization") else { throw CloudError.badResponse }
                    asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": password]])
                }
                guard try await asset.load(.isPlayable) else { fallsBack = true; return }
                let length = try await asset.load(.duration).seconds
                guard !Task.isCancelled else { return }
                duration = length.isFinite ? length : 0
                let item = AVPlayerItem(asset: asset)
                player.replaceCurrentItem(with: item)
                if let saved = Watched.shared.position(of: film.item, account) { await player.seek(to: CMTime(seconds: saved, preferredTimescale: 600)) }
                if !paused { play() }
                await readTracks(asset, item)
            } catch {
                guard !Task.isCancelled, !error.isCancellation else { return }
                Journal.shared.write(tr("Видео"), error)
                fallsBack = true
            }
        }
    }

    private func watch() {
        clock = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] now in
            MainActor.assumeIsolated { if let self, now.seconds.isFinite { self.time = now.seconds } }
        }
        watchers = [
            player.observe(\.timeControlStatus) { [weak self] player, _ in
                let status = player.timeControlStatus
                Task { @MainActor in
                    self?.buffering = status == .waitingToPlayAtSpecifiedRate
                    // Паузу мог поставить и сам iPhone: звонок, кнопка на наушниках.
                    if status == .paused, self?.duration ?? 0 > 0 { self?.paused = true } else if status == .playing { self?.paused = false }
                }
            },
            player.observe(\.currentItem?.status) { [weak self] player, _ in
                let failed = player.currentItem?.status == .failed
                Task { @MainActor in if failed { self?.fallsBack = true } }
            },
        ]
    }

    private func readTracks(_ asset: AVURLAsset, _ item: AVPlayerItem) async {
        var found: [FilmTrack] = []
        for (kind, sort) in [("audio", AVMediaCharacteristic.audible), ("sub", .legible)] {
            guard let group = try? await asset.loadMediaSelectionGroup(for: sort) else { continue }
            groups[kind] = group
            let current = item.currentMediaSelection.selectedMediaOption(in: group)
            for (index, option) in group.options.enumerated() where !option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) {
                found.append(FilmTrack(id: index + 1, kind: kind, title: option.displayName.capitalizedFirst))
                if option == current { if kind == "audio" { audio = index + 1 } else { subtitles = index + 1 } }
            }
        }
        tracks = found
    }

    private func play() {
        paused = false
        player.playImmediately(atRate: speed)
    }

    func toggle() {
        guard paused else { return pause() }
        if duration > 0, time >= duration - 0.5 { seek(to: 0) }
        play()
    }

    func pause() { player.pause(); paused = true }
    func skip(_ seconds: Double) { seek(to: min(max(0, time + seconds), max(duration - 0.1, 0))) }

    func seek(to seconds: Double) {
        time = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: CMTime(value: 1, timescale: 2))
    }

    func setSpeed(_ speed: Double) {
        self.speed = Float(speed)
        if !paused { player.rate = Float(speed) }
    }

    func choose(_ track: FilmTrack) {
        guard let group = groups[track.kind], group.options.indices.contains(track.id - 1) else { return }
        player.currentItem?.select(group.options[track.id - 1], in: group)
        if track.kind == "audio" { audio = track.id } else { subtitles = track.id }
    }

    func hideSubtitles() {
        if let group = groups["sub"] { player.currentItem?.select(nil, in: group) }
        subtitles = 0
    }

    func float() { window?.startPictureInPicture() }
    var isFloating: Bool { window?.isPictureInPictureActive ?? false }

    func stop() {
        guard let film else { return }
        loading?.cancel()
        if duration > 0 { Watched.shared.save(time, of: duration, film.item, account) }
        if let clock { player.removeTimeObserver(clock) }
        clock = nil
        watchers = []
        window?.delegate = nil
        window?.stopPictureInPicture()
        window = nil
        player.replaceCurrentItem(with: nil)
        self.film = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

extension AppleEngine: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { started?() }
    }

    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            restore?()
            done(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        MainActor.assumeIsolated { closed?() }
    }
}

struct AppleSurface: UIViewRepresentable {
    let engine: AppleEngine
    let fills: Bool

    final class Surface: UIView {
        var film: AVPlayerLayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            film?.frame = bounds
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.backgroundColor = .black
        view.film = engine.layer
        view.layer.addSublayer(engine.layer)
        return view
    }

    func updateUIView(_ view: Surface, context: Context) { engine.layer.videoGravity = fills ? .resizeAspectFill : .resizeAspect }
}

/// Кнопка AirPlay.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = UIColor(AppSettings.shared.accent.ring)
        view.prioritizesVideoDevices = true
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
