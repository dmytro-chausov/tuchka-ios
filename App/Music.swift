import AVFoundation
import CloudCore
import MediaPlayer
import SwiftUI

/// Музыка с сервера: очередь, экран блокировки, кнопки наушников.
@MainActor @Observable
final class MusicPlayer {
    private(set) var queue: [RemoteItem] = []
    private(set) var index = 0
    private(set) var playing = false
    private(set) var loading = false
    private(set) var time = 0.0
    private(set) var duration = 0.0
    private(set) var title = ""
    private(set) var artist = ""
    private(set) var cover: UIImage?
    var repeats = false
    @ObservationIgnored var failed: (Error) -> Void = { _ in }
    @ObservationIgnored private let player = AVPlayer()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var watchers: [any NSObjectProtocol] = []
    @ObservationIgnored private var clock: Any?
    private let client: CloudClient
    private let offline: OfflineStore

    init(client: CloudClient, offline: OfflineStore) {
        self.client = client
        self.offline = offline
    }

    var current: RemoteItem? { queue.indices.contains(index) ? queue[index] : nil }

    static func plays(_ item: RemoteItem) -> Bool {
        ["mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "alac"].contains((item.name as NSString).pathExtension.lowercased())
    }

    func play(_ items: [RemoteItem], from start: Int = 0) {
        queue = items
        index = start
        connect()
        open()
    }

    func toggle() {
        guard current != nil else { return }
        if playing { pause() } else {
            try? AVAudioSession.sharedInstance().setActive(true)
            player.play()
            playing = true
            announce()
        }
    }

    func pause() {
        player.pause()
        playing = false
        announce()
    }

    func next() {
        guard !queue.isEmpty else { return }
        if index + 1 < queue.count { index += 1 } else if repeats { index = 0 } else { return pause() }
        open()
    }

    func previous() {
        // Как в «Музыке»: сначала к началу песни, потом к прошлой.
        if time > 3 || index == 0 { return seek(to: 0) }
        index -= 1
        open()
    }

    func seek(to seconds: Double) {
        time = seconds
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600)) { [weak self] _ in Task { @MainActor in self?.announce() } }
    }

    func stop() {
        task?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        queue = []
        playing = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        let center = MPRemoteCommandCenter.shared()
        for command in [center.playCommand, center.pauseCommand, center.togglePlayPauseCommand, center.nextTrackCommand, center.previousTrackCommand, center.changePlaybackPositionCommand] {
            command.removeTarget(nil)
        }
        watchers.forEach(NotificationCenter.default.removeObserver)
        watchers = []
        if let clock { player.removeTimeObserver(clock) }
        clock = nil
    }

    private func open() {
        guard let item = current else { return }
        task?.cancel()
        player.pause()
        title = (item.name as NSString).deletingPathExtension
        artist = RemotePath.name(RemotePath.parent(item.path))
        cover = nil
        time = 0
        duration = 0
        loading = true
        playing = true
        announce()
        task = Task {
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try AVAudioSession.sharedInstance().setActive(true)
                let asset = try await asset(for: item)
                guard !Task.isCancelled else { return }
                player.replaceCurrentItem(with: AVPlayerItem(asset: asset))
                if playing { player.play() }
                loading = false
                let length = try await asset.load(.duration).seconds
                let tags = (try? await asset.load(.commonMetadata)) ?? []
                let name = try? await AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: .commonIdentifierTitle).first?.load(.stringValue)
                let author = try? await AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: .commonIdentifierArtist).first?.load(.stringValue)
                let picture = try? await AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: .commonIdentifierArtwork).first?.load(.dataValue)
                guard !Task.isCancelled else { return }
                duration = length.isFinite ? length : 0
                if let name, !name.isEmpty { title = name }
                if let author, !author.isEmpty { artist = author }
                cover = picture.flatMap(UIImage.init(data:))
                announce()
            } catch {
                guard !Task.isCancelled, !error.isCancellation else { return }
                loading = false
                playing = false
                failed(error)
            }
        }
    }

    private func asset(for item: RemoteItem) async throws -> AVURLAsset {
        if let file = offline.file(for: item, anyVersion: true) { return AVURLAsset(url: file) }
        let request = client.fileRequest(item.path)
        // Проигрыватель Apple подтверждённый вручную сертификат не примет: такую песню сначала скачиваем.
        if client.account.trustedCertificate == nil, let url = request.url, let password = request.value(forHTTPHeaderField: "Authorization") {
            return AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": password]])
        }
        let folder = Cache.url("music", item.id + item.etag), file = folder.appending(path: item.name)
        if !FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try await client.download(item.path, to: file)
        }
        return AVURLAsset(url: file)
    }

    private func connect() {
        guard clock == nil else { return }
        clock = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] now in
            MainActor.assumeIsolated { if let self, !self.loading { self.time = now.seconds } }
        }
        let center = NotificationCenter.default
        watchers = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
                let ended = note.object as? AVPlayerItem
                MainActor.assumeIsolated { if let self, ended === self.player.currentItem { self.next() } }
            },
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
                let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                MainActor.assumeIsolated {
                    guard let self, self.current != nil else { return }
                    if began { if self.playing { self.pause() } } else if options.contains(.shouldResume), !self.playing { self.toggle() }
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                // Вынули наушники: молчим, а не играем на всю комнату.
                let lost = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
                MainActor.assumeIsolated { if lost, let self, self.playing { self.pause() } }
            },
        ]
        let commands = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (MusicPlayer) -> Void) {
            command.addTarget { [weak self] _ in
                Task { @MainActor in if let self { action(self) } }
                return .success
            }
        }
        on(commands.playCommand) { if !$0.playing { $0.toggle() } }
        on(commands.pauseCommand) { $0.pause() }
        on(commands.togglePlayPauseCommand) { $0.toggle() }
        on(commands.nextTrackCommand) { $0.next() }
        on(commands.previousTrackCommand) { $0.previous() }
        commands.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else { return .commandFailed }
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
    }

    private func announce() {
        guard current != nil else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title, MPMediaItemPropertyArtist: artist, MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time, MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
        ]
        if let cover { info[MPMediaItemPropertyArtwork] = Self.artwork(cover) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Система просит обложку в своём потоке, поэтому замыкание не должно быть привязано к главному.
    nonisolated private static func artwork(_ image: UIImage) -> MPMediaItemArtwork { MPMediaItemArtwork(boundsSize: image.size) { _ in image } }
}

struct MusicView: View {
    @Environment(Session.self) private var session
    @State private var items: [RemoteItem] = []
    @State private var loaded = false
    @State private var problem: String?
    @State private var text = ""

    private struct Album: Identifiable { let id: String; let songs: [RemoteItem] }

    private var albums: [Album] {
        Dictionary(grouping: session.hidden.visible(items)) { RemotePath.parent($0.path) }
            .map { Album(id: $0.key, songs: $0.value.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) }
            .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    var body: some View {
        let query = text.trimmingCharacters(in: .whitespaces)
        List {
            if query.isEmpty {
                if !items.isEmpty {
                    Button(tr("Перемешать всё"), systemImage: "shuffle") { session.music.play(session.hidden.visible(items).shuffled()) }.font(.body.weight(.semibold))
                }
                ForEach(albums) { album in
                    NavigationLink { SongList(folder: album.id, songs: album.songs) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(album.id.isEmpty ? tr("Файлы") : RemotePath.name(album.id)).font(.body.weight(.semibold)).lineLimit(1)
                            Text(plural(album.songs.count, tr("песня"), tr("песни"), tr("песен"))).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                let found = session.hidden.visible(items).filter { $0.path.localizedStandardContains(query) }
                ForEach(Array(found.enumerated()), id: \.element.id) { index, song in SongRow(song: song) { session.music.play(found, from: index) } }
            }
        }
        .listStyle(.plain)
        .overlay {
            if items.isEmpty {
                if !loaded { ProgressView() }
                else if let problem { ContentUnavailableView(tr("Не получилось"), systemImage: "wifi.exclamationmark", description: Text(problem)) }
                else { ContentUnavailableView(tr("Музыки пока нет"), systemImage: "music.note", description: Text(tr("Загрузите на сервер MP3, M4A или FLAC, и они появятся здесь."))) }
            }
        }
        .searchable(text: $text, prompt: tr("Песня или папка"))
        .navigationTitle(tr("Музыка"))
        .navigationBarTitleDisplayMode(.inline)
        .modifier(MiniPlayer())
        .refreshable { await load() }
        .task(id: session.revision) { await load() }
    }

    private func load() async {
        do {
            items = try await session.client.music().filter(MusicPlayer.plays)
            problem = nil
        } catch {
            guard !error.isCancellation else { return }
            problem = error.russian
        }
        loaded = true
    }
}

private struct SongList: View {
    @Environment(Session.self) private var session
    let folder: String
    let songs: [RemoteItem]

    var body: some View {
        List {
            HStack(spacing: 12) {
                Button { session.music.play(songs) } label: { Label(tr("Слушать"), systemImage: "play.fill").frame(maxWidth: .infinity) }
                Button { session.music.play(songs.shuffled()) } label: { Label(tr("Перемешать"), systemImage: "shuffle").frame(maxWidth: .infinity) }
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large).font(.subheadline.weight(.semibold)).listRowSeparator(.hidden)
            ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in SongRow(song: song) { session.music.play(songs, from: index) } }
        }
        .listStyle(.plain)
        .navigationTitle(folder.isEmpty ? tr("Файлы") : RemotePath.name(folder))
        .navigationBarTitleDisplayMode(.inline)
        .modifier(MiniPlayer())
    }
}

private struct SongRow: View {
    @Environment(Session.self) private var session
    let song: RemoteItem
    let play: () -> Void

    var body: some View {
        let current = session.music.current?.id == song.id
        Button(action: play) {
            HStack {
                Text((song.name as NSString).deletingPathExtension).lineLimit(1).fontWeight(current ? .semibold : .regular)
                    .foregroundStyle(current ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                Spacer(minLength: 8)
                if session.offline.contains(song) { Image(systemName: "arrow.down.circle.fill").font(.footnote).foregroundStyle(.secondary) }
            }
            .frame(minHeight: 36).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contextMenu {
            let saved = session.offline.contains(song)
            Button(saved ? tr("Убрать с iPhone") : tr("Слушать без интернета"), systemImage: saved ? "xmark.circle" : "arrow.down.circle") { session.offline.toggle(song) }
        }
    }
}

/// Полоска внизу: что играет сейчас.
private struct MiniPlayer: ViewModifier {
    @Environment(Session.self) private var session
    @State private var open = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if session.music.current != nil {
                    HStack(spacing: 12) {
                        Button { open = true } label: {
                            HStack(spacing: 12) {
                                Cover(image: session.music.cover).frame(width: 42, height: 42)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(session.music.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(session.music.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        Button(session.music.playing ? tr("Пауза") : tr("Играть"), systemImage: session.music.playing ? "pause.fill" : "play.fill") { session.music.toggle() }
                        Button(tr("Следующая"), systemImage: "forward.fill") { session.music.next() }
                    }
                    .labelStyle(.iconOnly).font(.title3)
                    .padding(10).background(.regularMaterial, in: .rect(cornerRadius: 18)).padding(.horizontal, 12).padding(.bottom, 6)
                }
            }
            .sheet(isPresented: $open) { NowPlaying() }
    }
}

private struct Cover: View {
    let image: UIImage?

    var body: some View {
        Color(uiColor: .tertiarySystemFill).aspectRatio(1, contentMode: .fit)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } else { Image(systemName: "music.note").foregroundStyle(.secondary) } }
            .clipShape(.rect(cornerRadius: 10))
    }
}

private struct NowPlaying: View {
    @Environment(Session.self) private var session
    @State private var dragged: Double?

    var body: some View {
        @Bindable var music = session.music
        VStack(spacing: 26) {
            Cover(image: music.cover).font(.system(size: 80)).frame(maxWidth: 320).padding(.top, 34)
            VStack(spacing: 4) {
                Text(music.title).font(.title2.bold()).multilineTextAlignment(.center).lineLimit(2)
                Text(music.artist).foregroundStyle(.secondary).lineLimit(1)
            }
            VStack(spacing: 4) {
                Slider(value: Binding(get: { dragged ?? min(music.time, max(music.duration, 1)) }, set: { dragged = $0 }), in: 0...max(music.duration, 1)) { editing in
                    if !editing, let target = dragged { music.seek(to: target); dragged = nil }
                }
                HStack { Text(Self.clock(dragged ?? music.time)); Spacer(); Text(Self.clock(music.duration)) }
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 48) {
                Button(tr("Предыдущая"), systemImage: "backward.fill") { music.previous() }.font(.title)
                Button(music.playing ? tr("Пауза") : tr("Играть"), systemImage: music.playing ? "pause.circle.fill" : "play.circle.fill") { music.toggle() }.font(.system(size: 66))
                Button(tr("Следующая"), systemImage: "forward.fill") { music.next() }.font(.title)
            }
            Toggle(tr("Повторять"), systemImage: "repeat", isOn: $music.repeats).toggleStyle(.button)
            Spacer(minLength: 0)
        }
        .labelStyle(.iconOnly).padding(.horizontal, 28)
        .overlay(alignment: .top) { if music.loading { ProgressView().padding(8) } }
        .presentationDragIndicator(.visible)
    }

    private static func clock(_ seconds: Double) -> String { String(format: "%d:%02d", Int(max(0, seconds)) / 60, Int(max(0, seconds)) % 60) }
}
