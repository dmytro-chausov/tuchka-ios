import CloudCore
import ImageIO
import SwiftUI

/// Просмотр фото: миниатюра видна сразу, чёткий снимок приходит на её место.
struct PhotoViewer: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    let show: FileOpener.PhotoShow
    @State private var current: String?
    @State private var controls = true
    @State private var zoomed = false
    @State private var share: SharedURL?
    @State private var preparing = false
    @State private var problem: String?

    init(show: FileOpener.PhotoShow) {
        self.show = show
        _current = State(initialValue: show.start.id)
    }

    private var item: RemoteItem { show.items.first { $0.id == current } ?? show.start }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(show.items) { photo in
                        PhotoPage(item: photo, active: photo.id == item.id, zoomed: $zoomed) { controls.toggle() }
                            .containerRelativeFrame([.horizontal, .vertical])
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $current)
            .scrollIndicators(.hidden)
            .scrollDisabled(zoomed)
            .ignoresSafeArea()
            // Смахнуть вниз: закрыть.
            .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { drag in
                if !zoomed, drag.translation.height > 110, drag.translation.height > abs(drag.translation.width) * 2 { dismiss() }
            })
            if controls { bar.transition(.opacity) }
        }
        .animation(.easeOut(duration: 0.2), value: controls)
        .statusBarHidden(!controls)
        .environment(\.colorScheme, .dark)
        .onChange(of: current) { problem = nil }
        .sheet(item: $share) { ShareSheet(items: $0.urls).presentationDetents([.medium, .large]) }
    }

    private var bar: some View {
        VStack {
            HStack(spacing: 12) {
                button(tr("Закрыть"), "xmark") { dismiss() }
                VStack(spacing: 1) {
                    Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    if item.modified != .distantPast { Text(item.modified.formatted(date: .long, time: .shortened)).font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity)
                button(tr("Отправить файл"), "square.and.arrow.up") { send() }.disabled(preparing).opacity(preparing ? 0.5 : 1)
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 14)
            .foregroundStyle(.white)
            .background { LinearGradient(colors: [.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea().allowsHitTesting(false) }
            Spacer()
            if let problem { Text(problem).font(.footnote).foregroundStyle(.white).padding(14).background(.ultraThinMaterial, in: .rect(cornerRadius: 14)).padding(20) }
        }
    }

    private func button(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44).background(.ultraThinMaterial, in: .circle).contentShape(.circle)
        }
        .accessibilityLabel(title)
    }

    private func send() {
        let photo = item
        preparing = true
        Task {
            defer { preparing = false }
            do { share = SharedURL(url: try await session.opener.original(photo)) } catch { if !error.isCancellation { problem = error.russian } }
        }
    }
}

private struct PhotoPage: View {
    @Environment(Session.self) private var session
    let item: RemoteItem
    let active: Bool
    @Binding var zoomed: Bool
    let tap: () -> Void
    @State private var image: UIImage?
    @State private var sharp = false
    @State private var progress = 0.0
    @State private var problem: String?
    @State private var attempt = 0

    private struct Job: Equatable { let active: Bool, attempt: Int }

    var body: some View {
        ZStack {
            if let image { ZoomableImage(image: image, active: active, zoomed: $zoomed, tap: tap).accessibilityIdentifier(sharp ? "photo-sharp" : "photo-preview") }
            else { Color.clear.contentShape(.rect).onTapGesture(perform: tap) }
            if let problem {
                VStack(spacing: 12) {
                    Text(problem).multilineTextAlignment(.center)
                    Button(tr("Повторить")) { self.problem = nil; attempt += 1 }.buttonStyle(.bordered).buttonBorderShape(.capsule)
                }
                .font(.subheadline).foregroundStyle(.white).padding(18).background(.ultraThinMaterial, in: .rect(cornerRadius: 20)).padding(30)
            }
        }
        // Ход загрузки не закрывает снимок.
        .overlay(alignment: .bottom) {
            if active, !sharp, problem == nil { ProgressRing(value: progress).frame(width: 26, height: 26).padding(10).background(.ultraThinMaterial, in: .circle).padding(.bottom, 44).allowsHitTesting(false) }
        }
        .task(id: Job(active: active, attempt: attempt)) { await load() }
        // Полный снимок занимает много памяти: у ушедших с экрана его не держим.
        .onDisappear { image = nil; sharp = false }
    }

    private func load() async {
        if image == nil { image = await Thumbnails.shared.image(for: item, client: session.client) }
        guard active, !sharp, !Task.isCancelled else { return }
        progress = 0
        // Большой файл идёт долго, поэтому сначала снимок размером с экран.
        let early = Task {
            guard item.size > 3_000_000, item.hasPreview, !session.opener.isReady(item) else { return }
            if let middle = await screenSized(), !sharp, !Task.isCancelled { image = middle }
        }
        defer { early.cancel() }
        do {
            let file = try await session.opener.original(item) { value in Task { @MainActor in progress = value } }
            let full = await Self.decode(file)
            guard !Task.isCancelled else { return }
            if let full { image = full; sharp = true }
            else { problem = image == nil ? tr("Этот снимок не открывается.") : nil; sharp = true }
        } catch { if !error.isCancellation, !Task.isCancelled { problem = error.russian } }
    }

    private func screenSized() async -> UIImage? {
        guard let data = try? await session.client.preview(fileID: item.fileID, size: 1600) else { return nil }
        return await UIImage(data: data)?.byPreparingForDisplay()
    }

    /// Снимок до 4096 точек по длинной стороне: чётко и при увеличении, а память телефона цела.
    nonisolated private static func decode(_ file: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: 4096] as CFDictionary
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options).map { UIImage(cgImage: $0) }
        }.value
    }
}

/// Увеличение щипком и двойным касанием.
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    let active: Bool
    @Binding var zoomed: Bool
    let tap: () -> Void

    func makeUIView(context: Context) -> ZoomScroll { ZoomScroll() }

    func updateUIView(_ view: ZoomScroll, context: Context) {
        view.tapped = tap
        view.zoomChanged = { if zoomed != $0 { zoomed = $0 } }
        view.show(image)
        if !active, view.zoomScale > 1 { view.setZoomScale(1, animated: false) }
    }

    final class ZoomScroll: UIScrollView, UIScrollViewDelegate {
        var tapped: () -> Void = {}
        var zoomChanged: (Bool) -> Void = { _ in }
        private let picture = UIImageView()
        private var laidOut = CGSize.zero
        private var shape: CGFloat = 0

        init() {
            super.init(frame: .zero)
            delegate = self
            maximumZoomScale = 6
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            contentInsetAdjustmentBehavior = .never
            isScrollEnabled = false
            picture.contentMode = .scaleAspectFit
            addSubview(picture)
            let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap))
            double.numberOfTapsRequired = 2
            let single = UITapGestureRecognizer(target: self, action: #selector(singleTap))
            single.require(toFail: double)
            addGestureRecognizer(double)
            addGestureRecognizer(single)
        }

        required init?(coder: NSCoder) { nil }

        func show(_ image: UIImage) {
            guard picture.image !== image else { return }
            picture.image = image
            let new = image.size.width / max(image.size.height, 1)
            // Чёткий снимок той же формы: увеличение, которое успели сделать, сохраняется.
            if abs(new - shape) > shape * 0.02 { shape = new; laidOut = .zero; setNeedsLayout() }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard shape > 0, bounds.width > 0, bounds.height > 0 else { return }
            if laidOut != bounds.size {
                laidOut = bounds.size
                zoomScale = 1
                let width = min(bounds.width, bounds.height * shape)
                picture.frame = CGRect(x: 0, y: 0, width: width, height: width / shape)
                contentSize = picture.frame.size
            }
            center()
        }

        private func center() {
            let x = max(0, (bounds.width - picture.frame.width) / 2), y = max(0, (bounds.height - picture.frame.height) / 2)
            let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
            guard contentInset != inset else { return }
            contentInset = inset
            if zoomScale <= 1 { contentOffset = CGPoint(x: -x, y: -y) }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            center()
            let on = zoomScale > 1.01
            isScrollEnabled = on
            Task { @MainActor [zoomChanged] in zoomChanged(on) }
        }

        @objc private func singleTap() { tapped() }

        @objc private func doubleTap(_ tap: UITapGestureRecognizer) {
            if zoomScale > 1.01 { return setZoomScale(1, animated: true) }
            let place = tap.location(in: picture), side = CGSize(width: bounds.width / 3, height: bounds.height / 3)
            zoom(to: CGRect(x: place.x - side.width / 2, y: place.y - side.height / 2, width: side.width, height: side.height), animated: true)
        }
    }
}
