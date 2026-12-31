import AVFoundation
import CloudCore
import Libmpv
import SwiftUI
import UIKit

/// Проигрыватель MPV для того, что не понимает проигрыватель Apple: MKV, AVI и прочее.
/// Сам в сеть не ходит: файл ему читает CloudClient, поэтому пароль и проверка сертификата остаются у нас.
@MainActor @Observable
final class MPVEngine {
    struct Track: Identifiable, Hashable {
        let id: Int
        let kind: String
        let title: String
    }

    private(set) var time = 0.0
    private(set) var duration = 0.0
    private(set) var paused = false
    private(set) var buffering = true
    private(set) var finished = false
    private(set) var problem: String?
    private(set) var tracks: [Track] = []
    private(set) var audio = 0
    private(set) var subtitles = 0
    private(set) var video = CGSize(width: 16, height: 9)
    @ObservationIgnored private var core: Core?

    static func plays(_ item: RemoteItem) -> Bool {
        ["mkv", "avi", "webm", "flv", "wmv", "ts", "m2ts", "mts", "mpg", "mpeg", "vob", "ogv", "3gp", "divx", "ogg", "opus", "wma"]
            .contains((item.name as NSString).pathExtension.lowercased()) && !item.isFolder
    }

    func start(_ film: FileOpener.Film, client: CloudClient, layer: CAMetalLayer) {
        guard core == nil else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let reader = film.file == nil ? RangeReader(client: client, path: film.item.path, size: film.item.size) : nil
        core = Core(layer: layer, reader: reader, file: film.file, from: WatchedPositions.position(of: film.item.id)) { [weak self] event in
            Task { @MainActor in self?.apply(event) }
        }
        if core == nil { problem = "Проигрыватель не запустился." }
    }

    private func apply(_ event: Core.Event) {
        switch event {
        case .time(let value): time = value
        case .duration(let value): duration = value
        case .paused(let value): paused = value
        case .buffering(let value): buffering = value
        case .size(let value):
            video = value
            // Высота букв считается от всего квадрата, а картинка занимает только его часть.
            core?.set("sub-scale", String(min(1, value.height / value.width)))
        case .loaded(let found, let audio, let subtitles):
            buffering = false
            tracks = found
            self.audio = audio
            self.subtitles = subtitles
        case .finished: finished = true
        case .failed(let code):
            Journal.shared.write("MPV: \(code)")
            problem = "Не удалось открыть это видео."
        }
    }

    func toggle() { core?.set("pause", paused ? "no" : "yes") }
    func pause() { core?.set("pause", "yes") }
    func skip(_ seconds: Double) { core?.command("seek", String(seconds), "relative") }
    func seek(to seconds: Double) { time = seconds; core?.command("seek", String(seconds), "absolute") }
    func setSpeed(_ speed: Double) { core?.set("speed", String(speed)) }

    func choose(_ track: Track) {
        core?.set(track.kind == "audio" ? "aid" : "sid", String(track.id))
        if track.kind == "audio" { audio = track.id } else { subtitles = track.id }
    }

    func hideSubtitles() { core?.set("sid", "no"); subtitles = 0 }

    /// В фоне рисовать нельзя, звук идёт дальше.
    func setVisible(_ visible: Bool) { core?.set("vid", visible ? "auto" : "no") }

    func stop(_ film: FileOpener.Film) {
        guard let core else { return }
        if duration > 0 { WatchedPositions.save(finished ? duration : time, of: duration, for: film.item.id) }
        core.close()
        self.core = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Сама библиотека libmpv. Все вызовы идут в своей очереди.
private final class Core: @unchecked Sendable {
    enum Event: Sendable {
        case time(Double), duration(Double), paused(Bool), buffering(Bool), size(CGSize)
        case loaded([MPVEngine.Track], audio: Int, subtitles: Int)
        case finished, failed(Int32)
    }

    private var mpv: OpaquePointer?
    private let queue = DispatchQueue(label: "mpv", qos: .userInitiated)
    private let layer: CAMetalLayer
    private let reader: RangeReader?
    private let report: @Sendable (Event) -> Void
    private var lastTime = -1.0

    /// Одно открытие файла: у каждого своё место чтения.
    private final class Stream {
        let reader: RangeReader
        var offset: Int64 = 0
        init(_ reader: RangeReader) { self.reader = reader }
    }

    init?(layer: CAMetalLayer, reader: RangeReader?, file: URL?, from start: Double?, report: @escaping @Sendable (Event) -> Void) {
        self.layer = layer
        self.reader = reader
        self.report = report
        guard let mpv = mpv_create() else { return nil }
        self.mpv = mpv
        var target = Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
        mpv_set_option(mpv, "wid", MPV_FORMAT_INT64, &target)
        var options = [
            "vo": "gpu-next", "gpu-api": "vulkan", "gpu-context": "moltenvk", "hwdec": "videotoolbox", "ao": "audiounit",
            "video-rotate": "no", "keep-open": "yes", "ytdl": "no", "load-scripts": "no", "config": "no",
            "sub-use-margins": "no", "sub-ass-force-margins": "no",
            "cache": "yes", "demuxer-max-bytes": "64MiB", "demuxer-max-back-bytes": "16MiB",
            "slang": "ru,uk,en", "alang": "ru,uk,en",
        ]
        if let start { options["start"] = String(start) }
        for (name, value) in options { mpv_set_option_string(mpv, name, value) }
        guard mpv_initialize(mpv) >= 0 else {
            mpv_terminate_destroy(mpv)
            self.mpv = nil
            return nil
        }
        if let reader {
            mpv_stream_cb_add_ro(mpv, "cloud", Unmanaged.passUnretained(reader).toOpaque()) { context, _, info in
                guard let context, let info else { return Int32(MPV_ERROR_LOADING_FAILED.rawValue) }
                let stream = Stream(Unmanaged<RangeReader>.fromOpaque(context).takeUnretainedValue())
                info.pointee.cookie = Unmanaged.passRetained(stream).toOpaque()
                info.pointee.read_fn = { cookie, buffer, count in
                    guard let cookie, let buffer else { return -1 }
                    let stream = Unmanaged<Stream>.fromOpaque(cookie).takeUnretainedValue()
                    guard let got = stream.reader.read(at: stream.offset, into: buffer, count: Int(min(count, 8 << 20))) else { return -1 }
                    stream.offset += Int64(got)
                    return Int64(got)
                }
                info.pointee.seek_fn = { cookie, offset in
                    guard let cookie else { return -1 }
                    Unmanaged<Stream>.fromOpaque(cookie).takeUnretainedValue().offset = offset
                    return offset
                }
                info.pointee.size_fn = { cookie in
                    guard let cookie else { return -1 }
                    return Unmanaged<Stream>.fromOpaque(cookie).takeUnretainedValue().reader.size
                }
                info.pointee.close_fn = { cookie in if let cookie { Unmanaged<Stream>.fromOpaque(cookie).release() } }
                return 0
            }
        }
        mpv_observe_property(mpv, 0, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(mpv, 0, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, "paused-for-cache", MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, "eof-reached", MPV_FORMAT_FLAG)
        mpv_observe_property(mpv, 0, "dwidth", MPV_FORMAT_INT64)
        mpv_observe_property(mpv, 0, "dheight", MPV_FORMAT_INT64)
        mpv_set_wakeup_callback(mpv, { context in
            guard let context else { return }
            let core = Unmanaged<Core>.fromOpaque(context).takeUnretainedValue()
            core.queue.async { core.readEvents() }
        }, Unmanaged.passUnretained(self).toOpaque())
        command("loadfile", file?.path ?? "cloud://film")
    }

    func command(_ parts: String...) {
        queue.async { [self] in
            guard let mpv else { return }
            var arguments: [UnsafePointer<CChar>?] = parts.map { UnsafePointer(strdup($0)) } + [nil]
            mpv_command_async(mpv, 0, &arguments)
            arguments.forEach { free(UnsafeMutablePointer(mutating: $0)) }
        }
    }

    func set(_ name: String, _ value: String) {
        queue.async { [self] in if let mpv { mpv_set_property_string(mpv, name, value) } }
    }

    /// Закрытие ждёт потоки mpv, поэтому идёт в очереди, а не на экране.
    func close() {
        reader?.cancel()
        if let mpv { mpv_set_wakeup_callback(mpv, nil, nil) }
        queue.async { [self] in
            guard let mpv else { return }
            self.mpv = nil
            mpv_terminate_destroy(mpv)
        }
    }

    private func string(_ name: String) -> String? {
        guard let mpv, let text = mpv_get_property_string(mpv, name) else { return nil }
        defer { mpv_free(text) }
        return String(cString: text)
    }

    private func readEvents() {
        while let mpv, let event = mpv_wait_event(mpv, 0), event.pointee.event_id != MPV_EVENT_NONE {
            switch event.pointee.event_id {
            case MPV_EVENT_FILE_LOADED: loaded()
            case MPV_EVENT_END_FILE:
                if let end = event.pointee.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee, end.reason == MPV_END_FILE_REASON_ERROR {
                    report(.failed(end.error))
                }
            case MPV_EVENT_PROPERTY_CHANGE:
                if let property = event.pointee.data?.assumingMemoryBound(to: mpv_event_property.self).pointee { changed(property) }
            default: break
            }
        }
    }

    private func changed(_ property: mpv_event_property) {
        guard let data = property.data else { return }
        let flag = property.format == MPV_FORMAT_FLAG && data.assumingMemoryBound(to: Int32.self).pointee != 0
        switch String(cString: property.name) {
        case "time-pos":
            let value = data.assumingMemoryBound(to: Double.self).pointee
            // На экране хватает четырёх обновлений в секунду.
            if abs(value - lastTime) >= 0.25 { lastTime = value; report(.time(value)) }
        case "duration": report(.duration(data.assumingMemoryBound(to: Double.self).pointee))
        case "pause": report(.paused(flag))
        case "paused-for-cache": report(.buffering(flag))
        case "eof-reached": if flag { report(.finished) }
        case "dwidth", "dheight":
            if let width = string("dwidth").flatMap({ Double($0) }), let height = string("dheight").flatMap({ Double($0) }), width > 0, height > 0 {
                report(.size(CGSize(width: width, height: height)))
            }
        default: break
        }
    }

    private func loaded() {
        let count = string("track-list/count").flatMap { Int($0) } ?? 0
        var tracks: [MPVEngine.Track] = []
        for index in 0..<count {
            let kind = string("track-list/\(index)/type") ?? ""
            guard kind == "audio" || kind == "sub", let id = string("track-list/\(index)/id").flatMap({ Int($0) }) else { continue }
            let language = string("track-list/\(index)/lang").map { Locale(identifier: "ru").localizedString(forLanguageCode: $0) ?? $0 }
            let title = [language, string("track-list/\(index)/title")].compactMap { $0 }.joined(separator: ", ")
            tracks.append(.init(id: id, kind: kind, title: title.isEmpty ? "Дорожка \(id)" : title.capitalizedFirst))
        }
        report(.loaded(tracks, audio: string("aid").flatMap { Int($0) } ?? 0, subtitles: string("sid").flatMap { Int($0) } ?? 0))
    }
}

/// Слой, в который рисует mpv.
private final class FilmLayer: CAMetalLayer {
    /// MoltenVK на миг ставит размер 1×1, и картинка мигает.
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set { if newValue.width > 1, newValue.height > 1 { super.drawableSize = newValue } }
    }
}

/// MPV узнаёт размер экрана только при запуске, и после поворота рисовал бы под прежний.
/// Поэтому он всегда рисует в один и тот же квадрат, а поворот, растягивание и обрезку делает iPhone, двигая слой.
private struct FilmSurface: UIViewRepresentable {
    let video: CGSize
    let fills: Bool
    let ready: (CAMetalLayer) -> Void

    final class Surface: UIView {
        let film = FilmLayer()
        var ready: ((CAMetalLayer) -> Void)?
        var video = CGSize(width: 16, height: 9)
        var fills = false

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let screen = window?.screen, bounds.width > 1 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if ready != nil {
                let side = max(screen.nativeBounds.width, screen.nativeBounds.height)
                film.contentsScale = screen.nativeScale
                film.bounds = CGRect(x: 0, y: 0, width: side / screen.nativeScale, height: side / screen.nativeScale)
                film.drawableSize = CGSize(width: side, height: side)
            }
            place()
            CATransaction.commit()
            if let ready { self.ready = nil; ready(film) }
        }

        func place() {
            let side = film.bounds.width, shape = video.width / video.height
            guard side > 0, shape.isFinite, shape > 0 else { return }
            let picture = shape >= 1 ? CGSize(width: side, height: side / shape) : CGSize(width: side * shape, height: side)
            let across = bounds.width / picture.width, down = bounds.height / picture.height
            let scale = fills && bounds.width > bounds.height ? max(across, down) : min(across, down)
            film.position = CGPoint(x: bounds.midX, y: bounds.midY)
            film.transform = CATransform3DMakeScale(scale, scale, 1)
        }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.backgroundColor = .black
        view.clipsToBounds = true
        view.film.framebufferOnly = true
        view.film.backgroundColor = UIColor.black.cgColor
        view.layer.addSublayer(view.film)
        view.ready = ready
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        guard view.video != video || view.fills != fills else { return }
        view.video = video
        view.fills = fills
        view.place()
    }
}

struct FilmView: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    let film: FileOpener.Film
    @State private var engine = MPVEngine()
    @State private var controls = true
    @State private var dragged: Double?
    @State private var speed = 1.0
    @AppStorage("filmFills") private var fills = false
    @Environment(\.verticalSizeClass) private var height
    @State private var touched = Date.now

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            FilmSurface(video: engine.video, fills: fills) { engine.start(film, client: session.client, layer: $0) }.ignoresSafeArea()
                .accessibilityIdentifier("film")
            Color.clear.contentShape(.rect).ignoresSafeArea()
                .onTapGesture { controls.toggle(); touched = .now }
                .gesture(MagnifyGesture().onEnded { fills = $0.magnification > 1 })
            if let problem = engine.problem {
                VStack(spacing: 16) {
                    Text(problem).foregroundStyle(.white)
                    Button("Скачать файл") { dismiss(); session.opener.send([film.item]) }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                }
            } else if engine.buffering { ProgressView().controlSize(.large).tint(.white).allowsHitTesting(false) }
            if controls || engine.problem != nil { panel.transition(.opacity) }
        }
        .animation(.easeOut(duration: 0.2), value: controls)
        .statusBarHidden(!controls)
        .persistentSystemOverlays(controls ? .automatic : .hidden)
        .environment(\.colorScheme, .dark)
        .onChange(of: phase) { _, new in
            if new == .background { engine.setVisible(false) } else if new == .active { engine.setVisible(true) }
        }
        .onChange(of: engine.paused, initial: true) { _, paused in UIApplication.shared.isIdleTimerDisabled = !paused }
        // Кнопки сами прячутся, пока видео идёт.
        .task(id: touched) {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled, !engine.paused, dragged == nil { controls = false }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            engine.stop(film)
        }
    }

    private var panel: some View {
        VStack {
            HStack(spacing: 12) {
                button("Закрыть", "xmark") { dismiss() }
                Text(film.item.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if height == .compact { button(fills ? "Показать целиком" : "На весь экран", fills ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") { fills.toggle() } }
                menu
            }
            Spacer()
            HStack(spacing: 44) {
                button("Назад на 15 секунд", "gobackward.15", size: 30) { engine.skip(-15) }
                button(engine.paused ? "Играть" : "Пауза", engine.paused ? "play.fill" : "pause.fill", size: 44) { engine.toggle() }
                button("Вперёд на 15 секунд", "goforward.15", size: 30) { engine.skip(15) }
            }
            Spacer()
            VStack(spacing: 6) {
                Slider(value: Binding(get: { dragged ?? min(engine.time, max(engine.duration, 1)) }, set: { dragged = $0 }), in: 0...max(engine.duration, 1)) { editing in
                    touched = .now
                    if !editing, let target = dragged {
                        engine.seek(to: target)
                        dragged = nil
                    }
                }
                HStack {
                    Text(Self.clock(dragged ?? engine.time)).accessibilityIdentifier("film-time")
                    Spacer()
                    Text(Self.clock(engine.duration))
                }
                .font(.footnote.monospacedDigit())
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(Color.black.opacity(0.35).ignoresSafeArea().allowsHitTesting(false))
    }

    private var menu: some View {
        Menu("Звук и субтитры", systemImage: "ellipsis.circle") {
            let sounds = engine.tracks.filter { $0.kind == "audio" }, texts = engine.tracks.filter { $0.kind == "sub" }
            if sounds.count > 1 {
                Menu("Озвучка", systemImage: "waveform") { ForEach(sounds) { track in choice(track.title, engine.audio == track.id) { engine.choose(track) } } }
            }
            if !texts.isEmpty {
                Menu("Субтитры", systemImage: "captions.bubble") {
                    choice("Выключены", engine.subtitles == 0) { engine.hideSubtitles() }
                    ForEach(texts) { track in choice(track.title, engine.subtitles == track.id) { engine.choose(track) } }
                }
            }
            Menu("Скорость", systemImage: "gauge.with.dots.needle.67percent") {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { value in choice("\(value.formatted())×", speed == value) { speed = value; engine.setSpeed(value) } }
            }
        }
        .labelStyle(.iconOnly).font(.title2).frame(width: 44, height: 44)
    }

    private func choice(_ title: String, _ on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { if on { Label(title, systemImage: "checkmark") } else { Text(title) } }
    }

    private func button(_ title: String, _ symbol: String, size: CGFloat = 20, action: @escaping () -> Void) -> some View {
        Button { touched = .now; action() } label: {
            Image(systemName: symbol).font(.system(size: size, weight: .semibold)).frame(width: max(44, size + 16), height: max(44, size + 16)).contentShape(.rect)
        }
        .accessibilityLabel(title)
    }

    private static func clock(_ seconds: Double) -> String {
        let all = Int(max(0, seconds.isFinite ? seconds : 0))
        return all >= 3600 ? String(format: "%d:%02d:%02d", all / 3600, all / 60 % 60, all % 60) : String(format: "%d:%02d", all / 60, all % 60)
    }
}
