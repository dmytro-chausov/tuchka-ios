import CloudCore
import SwiftUI
import UIKit

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
    }

    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { UIColor(Color(hex: $0.userInterfaceStyle == .dark ? dark : light)) })
    }
}

enum Accent: String, CaseIterable, Identifiable {
    case emerald, turquoise, blue, indigo, violet, raspberry, coral, amber, graphite

    var id: Self { self }

    var title: String {
        switch self {
        case .emerald: "Смарагд"
        case .turquoise: "Бирюза"
        case .blue: "Голубой"
        case .indigo: "Индиго"
        case .violet: "Фиолетовый"
        case .raspberry: "Малина"
        case .coral: "Коралл"
        case .amber: "Янтарь"
        case .graphite: "Графит"
        }
    }

    /// Верх папки, низ папки, задняя стенка, третий цвет кольца.
    private var values: (top: UInt32, bottom: UInt32, back: UInt32, extra: UInt32) {
        switch self {
        case .emerald: (0x2fe6a6, 0x00b877, 0x008f5d, 0xffc53d)
        case .turquoise: (0x4fe3e6, 0x0bb4c4, 0x078797, 0xffb84d)
        case .blue: (0x7cc8ff, 0x3f9df5, 0x2f86dd, 0xffc04a)
        case .indigo: (0x8d9dff, 0x4f62f0, 0x3646c4, 0xff9f6b)
        case .violet: (0xc79bff, 0x9550f2, 0x7032c8, 0xffb457)
        case .raspberry: (0xff86b4, 0xee3a7e, 0xbd1f5c, 0xffc04a)
        case .coral: (0xff9d80, 0xfb5a3a, 0xcc3a1e, 0x4fb6b0)
        case .amber: (0xffd76a, 0xf9ab12, 0xcc8000, 0x4d8fd6)
        case .graphite: (0xa3acba, 0x626c7c, 0x444c5a, 0xffb347)
        }
    }

    var top: Color { Color(hex: values.top) }
    var bottom: Color { Color(hex: values.bottom) }
    var back: Color { Color(hex: values.back) }
    var extra: Color { Color(hex: values.extra) }
    var tint: Color { Color(light: self == .emerald ? 0x00a56b : values.bottom, dark: self == .emerald ? 0x12d694 : values.top) }
    var ring: Color { Color(light: values.bottom, dark: self == .emerald ? 0x12d694 : values.top) }
    var second: Color { self == .emerald ? Color(hex: 0x0d7f8c) : back }
}

/// Обычная папка из макета: задняя стенка с язычком и светлая передняя.
struct FolderIcon: View {
    let accent: Accent

    var body: some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            var back = Path(roundedRect: CGRect(x: 0, y: h * 0.12, width: w, height: h * 0.6), cornerRadius: w * 0.1)
            back.addPath(Path { p in
                p.move(to: CGPoint(x: 0, y: h * 0.4))
                p.addLine(to: CGPoint(x: 0, y: h * 0.12))
                p.addQuadCurve(to: CGPoint(x: w * 0.12, y: 0), control: .zero)
                p.addLine(to: CGPoint(x: w * 0.36, y: 0))
                p.addCurve(to: CGPoint(x: w * 0.6, y: h * 0.12), control1: CGPoint(x: w * 0.46, y: 0), control2: CGPoint(x: w * 0.48, y: h * 0.12))
                p.addLine(to: CGPoint(x: w * 0.6, y: h * 0.4))
                p.closeSubpath()
            })
            context.fill(back, with: .color(accent.back))
            let front = CGRect(x: 0, y: h * 0.25, width: w, height: h * 0.75)
            context.fill(Path(roundedRect: front, cornerRadius: w * 0.1),
                         with: .linearGradient(Gradient(colors: [accent.top, accent.bottom]), startPoint: front.origin, endPoint: CGPoint(x: 0, y: h)))
        }
        .frame(width: 41, height: 32)
        .accessibilityHidden(true)
    }
}

struct FileIcon: View {
    let kind: FileKind

    var body: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(kind.color)
            .frame(width: 41, height: 41)
            .background(kind.color.opacity(0.13), in: .rect(cornerRadius: 11))
            .accessibilityHidden(true)
    }
}

enum FileKind {
    case image, video, audio, pdf, text, table, slides, archive, code, other

    init(name: String, type: String) {
        let ext = (name as NSString).pathExtension.lowercased()
        switch true {
        case type.hasPrefix("image/"): self = .image
        case type.hasPrefix("video/"): self = .video
        case type.hasPrefix("audio/"): self = .audio
        case ext == "pdf": self = .pdf
        case ["xls", "xlsx", "ods", "csv", "numbers"].contains(ext): self = .table
        case ["ppt", "pptx", "odp", "key"].contains(ext): self = .slides
        case ["zip", "rar", "7z", "gz", "tar", "bz2", "xz"].contains(ext): self = .archive
        case ["swift", "js", "ts", "html", "css", "json", "xml", "py", "sh", "php", "yml", "yaml"].contains(ext): self = .code
        case type.hasPrefix("text/") || ["doc", "docx", "odt", "rtf", "pages", "txt", "md"].contains(ext): self = .text
        default: self = .other
        }
    }

    var symbol: String {
        switch self {
        case .image: "photo"
        case .video: "play.rectangle"
        case .audio: "music.note"
        case .pdf: "doc.richtext"
        case .text: "doc.text"
        case .table: "tablecells"
        case .slides: "rectangle.on.rectangle.angled"
        case .archive: "archivebox"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .other: "doc"
        }
    }

    var color: Color {
        switch self {
        case .image: Color(light: 0x0b9bb0, dark: 0x4fd3e6)
        case .video: Color(light: 0x8a4be0, dark: 0xb98bff)
        case .audio: Color(light: 0xe0397b, dark: 0xff86b4)
        case .pdf: Color(light: 0xe0452e, dark: 0xff8a73)
        case .text: Color(light: 0x3b7be0, dark: 0x82b4ff)
        case .table: Color(light: 0x1c9a5b, dark: 0x5bdc9a)
        case .slides: Color(light: 0xd98200, dark: 0xffc04a)
        case .archive, .code, .other: Color(light: 0x687181, dark: 0xa3acba)
        }
    }
}

/// Занятое и свободное место: две цифры, полоса и разбивка.
struct StorageBar: View {
    let storage: AppSettings.Storage
    let accent: Accent

    private struct Part: Identifiable {
        let id: String
        let size: Int64
        let color: Color
    }

    private var parts: [Part] {
        let service = storage.service.map { [Part(id: "Служебное", size: $0, color: .gray)] } ?? []
        guard let breakdown = storage.breakdown else { return [Part(id: "Ваши файлы", size: storage.used, color: accent.ring)] + service }
        let photos = min(breakdown.photos, storage.used)
        let videos = min(breakdown.videos, storage.used - photos)
        return [
            Part(id: "Фото", size: photos, color: accent.ring),
            Part(id: "Видео", size: videos, color: accent.second),
            Part(id: "Остальное", size: storage.used - photos - videos, color: accent.extra),
        ] + service
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                number(storage.usedTitle, storage.used.bytes, .leading, .primary)
                Spacer()
                if let left = storage.left { number("Осталось", left.bytes, .trailing, accent.tint) }
            }
            GeometryReader { space in
                let total = Double(max(storage.total ?? storage.used, 1))
                HStack(spacing: 2) {
                    ForEach(parts) { part in
                        // Совсем маленькая доля всё равно видна.
                        if part.size > 0 { Rectangle().fill(part.color).frame(width: max(4, (space.size.width - 4) * Double(part.size) / total)) }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: space.size.width, alignment: .leading)
                .background(Color(light: 0xe4e8ec, dark: 0x26262a))
                .clipShape(.capsule)
            }
            .frame(height: 14)
            .accessibilityHidden(true)
            .animation(.smooth, value: storage)
            if storage.breakdown != nil {
                Group {
                    if parts.count > 3 {
                        // Четыре подписи в одну строку не помещаются.
                        LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], spacing: 6) {
                            ForEach(parts) { legend($0) }
                        }
                    } else {
                        HStack(spacing: 6) {
                            ForEach(parts) { part in
                                legend(part)
                                if part.id != parts.last?.id { Spacer(minLength: 0) }
                            }
                        }
                    }
                }
                .font(.footnote).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
            }
        }
    }

    private func legend(_ part: Part) -> some View {
        HStack(spacing: 6) {
            Circle().fill(part.color).frame(width: 8, height: 8)
            Text("\(part.id) \(part.size.bytes)")
        }
    }

    private func number(_ title: String, _ value: String, _ side: HorizontalAlignment, _ color: Color) -> some View {
        VStack(alignment: side, spacing: 0) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.system(size: 28, weight: .bold)).foregroundStyle(color).minimumScaleFactor(0.6).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ProgressRing: View {
    let value: Double
    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 5)
            Circle().trim(from: 0, to: max(0.02, value)).stroke(.tint, style: StrokeStyle(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(-90))
        }
        .animation(.linear(duration: 0.2), value: value)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct SharedURL: Identifiable {
    let id = UUID()
    let urls: [URL]
    init(url: URL) { urls = [url] }
    init(urls: [URL]) { self.urls = urls }
}
