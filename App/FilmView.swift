import CloudCore
import AVFoundation
import MediaPlayer
import SwiftUI

/// Видео на весь экран: прозрачные кнопки, полоса внизу, жесты.
struct FilmView: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    let film: FileOpener.Film
    @State private var apple: AppleEngine?
    @State private var mpv: MPVEngine?
    @State private var controls = true
    @State private var dragged: Double?
    @State private var speed = 1.0
    @State private var touched = Date.now
    @State private var level: Level?
    @State private var levelStart: Double?
    @State private var jump: Int?
    @State private var brightness: CGFloat?
    @State private var turned = false
    @AppStorage("filmFills") private var fills = false

    private enum Level: Equatable { case brightness(Double), volume(Double) }

    init(film: FileOpener.Film) {
        self.film = film
        _apple = State(initialValue: film.usesMPV ? nil : film.playing ?? AppleEngine())
        _mpv = State(initialValue: film.usesMPV ? MPVEngine() : nil)
    }

    private var engine: any PlayerEngine {
        if let apple { return apple }
        return mpv!
    }

    var body: some View {
        GeometryReader { space in
            let wide = space.size.width > space.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                Group {
                    if let apple { AppleSurface(engine: apple, fills: fills && wide) }
                    else if let mpv { FilmSurface(video: mpv.video, fills: fills && wide) { mpv.start(film, client: session.client, layer: $0) } }
                }
                .ignoresSafeArea().accessibilityIdentifier("film")
                Color.clear.contentShape(.rect).ignoresSafeArea()
                    .gesture(taps(space.size.width))
                    .gesture(slide(space.size))
                    .simultaneousGesture(MagnifyGesture().onEnded { fills = $0.magnification > 1 })
                if let problem = engine.problem {
                    VStack(spacing: 16) {
                        Text(problem)
                        Button(tr("Скачать файл")) { dismiss(); session.opener.send([film.item]) }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                    }
                } else if engine.buffering, !controls { ProgressView().controlSize(.large).allowsHitTesting(false) }
                if controls || engine.problem != nil { panel(wide).transition(.opacity) }
                hints
            }
            .frame(width: space.size.width, height: space.size.height)
        }
        .foregroundStyle(.white).tint(.white)
        .animation(.easeOut(duration: 0.2), value: controls)
        .statusBarHidden(!controls)
        .persistentSystemOverlays(controls ? .automatic : .hidden)
        .environment(\.colorScheme, .dark)
        .background(SystemVolume.Holder().frame(width: 1, height: 1).opacity(0.01))
        .onAppear(perform: begin)
        .onChange(of: engine.fallsBack) { _, failed in if failed { useMPV() } }
        .onChange(of: phase) { _, new in
            if new == .background { mpv?.setVisible(false) } else if new == .active { mpv?.setVisible(true) }
        }
        .onChange(of: engine.paused, initial: true) { _, paused in UIApplication.shared.isIdleTimerDisabled = !paused }
        // Кнопки сами прячутся, пока видео идёт.
        .task(id: touched) {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled, !engine.paused, dragged == nil { controls = false }
        }
        .onDisappear(perform: end)
    }

    // MARK: Начало и конец

    private func begin() {
        guard let apple else { return }
        let opener = session.opener, film = film
        apple.started = { [weak apple] in
            opener.floating = apple
            opener.film = nil
        }
        apple.restore = { [weak apple] in
            guard let apple else { return }
            opener.floating = nil
            opener.film = .init(item: film.item, file: film.file, playing: apple)
        }
        apple.closed = { [weak apple] in
            // На весь экран не вернулось: окошко закрыли крестиком.
            guard opener.floating === apple else { return }
            apple?.stop()
            opener.floating = nil
        }
        apple.start(film, client: session.client)
    }

    private func end() {
        UIApplication.shared.isIdleTimerDisabled = false
        if let brightness { UIScreen.main.brightness = brightness }
        if turned { Self.turn(.portrait) }
        mpv?.stop(film)
        if let apple, session.opener.floating !== apple { apple.stop() }
    }

    private func useMPV() {
        guard let old = apple else { return }
        old.stop()
        mpv = MPVEngine()
        apple = nil
    }

    // MARK: Жесты

    private func taps(_ width: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2).onEnded { tap in
            guard tap.location.x < width * 0.4 || tap.location.x > width * 0.6 else { return engine.toggle() }
            leap(tap.location.x < width / 2 ? -10 : 10)
        }
        .exclusively(before: SpatialTapGesture().onEnded { _ in
            controls.toggle()
            touched = .now
        })
    }

    private func leap(_ seconds: Int) {
        engine.skip(Double(seconds))
        touched = .now
        jump = seconds
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            jump = nil
        }
    }

    /// Слева яркость, справа громкость.
    private func slide(_ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 14).onChanged { drag in
            let left = drag.startLocation.x < size.width / 2
            if levelStart == nil {
                // Горизонтальные движения и край экрана оставляем системе.
                guard abs(drag.translation.height) > abs(drag.translation.width), drag.startLocation.y > 40, drag.startLocation.y < size.height - 40 else { return }
                levelStart = left ? UIScreen.main.brightness : SystemVolume.value
                if left, brightness == nil { brightness = UIScreen.main.brightness }
            }
            guard let start = levelStart else { return }
            let value = min(max(start - drag.translation.height / (size.height * 0.7), 0), 1)
            if left {
                UIScreen.main.brightness = value
                level = .brightness(value)
            } else {
                SystemVolume.value = value
                level = .volume(value)
            }
        }
        .onEnded { _ in
            levelStart = nil
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                if levelStart == nil { level = nil }
            }
        }
    }

    @ViewBuilder private var hints: some View {
        if let level {
            let (symbol, value): (String, Double) = switch level {
            case .brightness(let value): ("sun.max.fill", value)
            case .volume(let value): (value == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", value)
            }
            HStack(spacing: 12) {
                Image(systemName: symbol)
                Capsule().fill(.white.opacity(0.25)).frame(width: 130, height: 6)
                    .overlay(alignment: .leading) { Capsule().fill(AppSettings.shared.accent.ring).frame(width: 130 * value, height: 6) }
            }
            .padding(.horizontal, 18).frame(height: 44).glass(.capsule)
            .frame(maxHeight: .infinity, alignment: .top).padding(.top, 20).allowsHitTesting(false)
        }
        if let jump {
            Label(tr("\(abs(jump)) секунд"), systemImage: jump < 0 ? "backward.fill" : "forward.fill").font(.headline)
                .padding(.horizontal, 18).frame(height: 44).glass(.capsule)
                .frame(maxWidth: .infinity, alignment: jump < 0 ? .leading : .trailing).padding(.horizontal, 60).allowsHitTesting(false)
        }
    }

    // MARK: Кнопки

    private func panel(_ wide: Bool) -> some View {
        ZStack {
            VStack {
                HStack(spacing: 10) {
                    circle(tr("Закрыть"), "xmark", 44, 17) { dismiss() }
                    Text((film.item.name as NSString).deletingPathExtension).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 18).frame(height: 44).glass(.capsule)
                    Spacer(minLength: 0)
                    if let apple {
                        HStack(spacing: 4) {
                            if apple.floats { icon(tr("Окошко поверх программ"), "pip.enter") { apple.float() } }
                            AirPlayButton().frame(width: 40, height: 40).accessibilityLabel("AirPlay")
                        }
                        .padding(.horizontal, 6).frame(height: 44).glass(.capsule)
                    }
                }
                Spacer()
                bar(wide)
            }
            HStack(spacing: 30) {
                circle(tr("Назад на 10 секунд"), "gobackward.10", 58, 23) { leap(-10) }
                Group {
                    if engine.buffering, engine.problem == nil { ProgressView().controlSize(.large).frame(width: 78, height: 78).glass(.circle) }
                    else { circle(engine.paused ? tr("Играть") : tr("Пауза"), engine.paused ? "play.fill" : "pause.fill", 78, 32) { engine.toggle() } }
                }
                circle(tr("Вперёд на 10 секунд"), "goforward.10", 58, 23) { leap(10) }
            }
            .opacity(engine.problem == nil ? 1 : 0)
        }
        .padding(.horizontal, wide ? 8 : 16).padding(.vertical, 12)
        .background {
            LinearGradient(colors: [.black.opacity(0.45), .clear, .clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea().allowsHitTesting(false)
        }
    }

    private func bar(_ wide: Bool) -> some View {
        let now = Text(Self.clock(dragged ?? engine.time)).accessibilityIdentifier("film-time")
        let left = Text("−" + Self.clock(max(0, engine.duration - (dragged ?? engine.time))))
        return Group {
            if wide {
                HStack(spacing: 14) {
                    now
                    scrubber
                    left
                    Divider().frame(height: 24)
                    tools(wide)
                }
                .padding(.leading, 20).padding(.trailing, 10).frame(height: 60).glass(.capsule)
            } else {
                VStack(spacing: 6) {
                    scrubber
                    HStack(spacing: 0) {
                        now
                        Text(" / " + Self.clock(engine.duration)).foregroundStyle(.white.opacity(0.7))
                        Spacer()
                        tools(wide)
                    }
                }
                .padding(.leading, 20).padding(.trailing, 14).padding(.top, 14).padding(.bottom, 6).glass(.rect(cornerRadius: 28))
            }
        }
        .font(.footnote.weight(.semibold).monospacedDigit())
    }

    private var scrubber: some View {
        GeometryReader { space in
            let value = engine.duration > 0 ? min(max((dragged ?? engine.time) / engine.duration, 0), 1) : 0
            Capsule().fill(.white.opacity(0.25))
                .overlay(alignment: .leading) { Capsule().fill(AppSettings.shared.accent.ring).frame(width: space.size.width * value) }
                .frame(height: dragged == nil ? 6 : 10)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    guard engine.duration > 0 else { return }
                    dragged = min(max(drag.location.x / space.size.width, 0), 1) * engine.duration
                    touched = .now
                }.onEnded { _ in
                    if let dragged { engine.seek(to: dragged) }
                    dragged = nil
                    touched = .now
                })
                .animation(.snappy, value: dragged == nil)
        }
        .frame(height: 34)
        .accessibilityElement()
        .accessibilityLabel(tr("Место в видео"))
        .accessibilityValue(Self.clock(engine.time))
        .accessibilityAdjustableAction { engine.skip($0 == .increment ? 10 : -10) }
    }

    private func tools(_ wide: Bool) -> some View {
        HStack(spacing: 4) {
            menu(tr("Субтитры и озвучка"), "captions.bubble") {
                let sounds = engine.tracks.filter { $0.kind == "audio" }, texts = engine.tracks.filter { $0.kind == "sub" }
                if !texts.isEmpty {
                    Section(tr("Субтитры")) {
                        choice(tr("Выключены"), engine.subtitles == 0) { engine.hideSubtitles() }
                        ForEach(texts) { track in choice(track.title, engine.subtitles == track.id) { engine.choose(track) } }
                    }
                }
                if sounds.count > 1 { Section(tr("Озвучка")) { ForEach(sounds) { track in choice(track.title, engine.audio == track.id) { engine.choose(track) } } } }
                if texts.isEmpty, sounds.count < 2 { Text(tr("В этом видео нет выбора")) }
                if apple != nil { Button(tr("Открыть в MPV"), systemImage: "arrow.triangle.2.circlepath") { useMPV() } }
            }
            menu(tr("Скорость"), "gauge.with.dots.needle.67percent") {
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { value in choice("\(value.formatted())×", speed == value) { speed = value; engine.setSpeed(value) } }
            }
            if wide {
                icon(fills ? tr("Показать целиком") : tr("На весь экран"), fills ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") { fills.toggle() }
            } else {
                // Стоя растягивать нечего: кладём видео набок, даже если поворот на iPhone заблокирован.
                icon(tr("Повернуть"), "arrow.up.left.and.arrow.down.right") {
                    turned = true
                    Self.turn(.landscapeRight)
                }
            }
        }
    }

    private static func turn(_ side: UIInterfaceOrientationMask) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: side)) { _ in }
    }

    private func menu(_ title: String, _ symbol: String, @ViewBuilder content: () -> some View) -> some View {
        Menu { content() } label: { Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).frame(width: 40, height: 40).contentShape(.rect) }
            .accessibilityLabel(title)
            .simultaneousGesture(TapGesture().onEnded { touched = .now })
    }

    private func choice(_ title: String, _ on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { if on { Label(title, systemImage: "checkmark") } else { Text(title) } }
    }

    private func icon(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button { touched = .now; action() } label: { Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).frame(width: 40, height: 40).contentShape(.rect) }
            .accessibilityLabel(title)
    }

    private func circle(_ title: String, _ symbol: String, _ side: CGFloat, _ size: CGFloat, action: @escaping () -> Void) -> some View {
        Button { touched = .now; action() } label: {
            Image(systemName: symbol).font(.system(size: size, weight: .semibold)).frame(width: side, height: side).contentShape(.circle)
        }
        .glass(.circle)
        .accessibilityLabel(title)
    }

    private static func clock(_ seconds: Double) -> String {
        let all = Int(max(0, seconds.isFinite ? seconds : 0))
        return all >= 3600 ? String(format: "%d:%02d:%02d", all / 3600, all / 60 % 60, all % 60) : String(format: "%d:%02d", all / 60, all % 60)
    }
}

private extension View {
    /// Стекло: на новых iOS настоящее, на прежних размытие.
    @ViewBuilder func glass(_ shape: some Shape) -> some View {
        if #available(iOS 26, *) { glassEffect(.regular.interactive(), in: shape) }
        else { background(.ultraThinMaterial, in: shape).overlay { shape.stroke(.white.opacity(0.18), lineWidth: 1) } }
    }
}

/// Громкость iPhone. Менять её напрямую iOS не даёт, поэтому двигаем её собственный ползунок, спрятанный на экране.
@MainActor
private enum SystemVolume {
    static weak var slider: UISlider?

    static var value: Double {
        get { Double(AVAudioSession.sharedInstance().outputVolume) }
        set { slider?.value = Float(newValue); slider?.sendActions(for: .valueChanged) }
    }

    struct Holder: UIViewRepresentable {
        func makeUIView(context: Context) -> MPVolumeView {
            let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
            SystemVolume.slider = view.subviews.compactMap { $0 as? UISlider }.first
            return view
        }

        func updateUIView(_ view: MPVolumeView, context: Context) {}
    }
}
