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

struct StorageRing: View {
    let storage: AppSettings.Storage
    let accent: Accent

    private struct Part: Identifiable {
        let id: String
        let size: Int64
        let color: Color
        /// Доля кольца от верхней точки до конца этой части.
        let end: Double
    }

    private var parts: [Part] {
        let breakdown = storage.breakdown ?? StorageBreakdown()
        let photos = min(breakdown.photos, storage.used)
        let videos = min(breakdown.videos, storage.used - photos)
        let other = storage.used - photos - videos
        let total = Double(max(storage.total ?? storage.used, 1))
        return [
            Part(id: "Фото", size: photos, color: accent.ring, end: Double(photos) / total),
            Part(id: "Видео", size: videos, color: accent.second, end: Double(photos + videos) / total),
            Part(id: "Остальное", size: other, color: accent.extra, end: min(1, Double(storage.used) / total)),
        ]
    }

    var body: some View {
        HStack(spacing: 26) {
            ZStack {
                Circle().stroke(Color(light: 0xe4e8ec, dark: 0x26262a), lineWidth: 13)
                if storage.breakdown == nil {
                    arc(min(1, Double(storage.used) / Double(max(storage.total ?? storage.used, 1))), accent.ring)
                } else {
                    // Каждая часть лежит поверх следующей, поэтому рисуем с конца.
                    ForEach(parts.reversed()) { part in if part.size > 0 { arc(part.end, part.color) } }
                }
                VStack(spacing: 1) {
                    Text(storage.used.bytes).font(.system(size: 23, weight: .bold)).minimumScaleFactor(0.6).lineLimit(1)
                    Text(storage.total.map { "из \($0.bytes)" } ?? "занято").font(.footnote).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)
            }
            .padding(6.5)
            .frame(width: 134, height: 134)
            .accessibilityElement(children: .combine)

            VStack(spacing: 15) {
                ForEach(parts) { part in
                    HStack(spacing: 9) {
                        Circle().fill(part.color).frame(width: 10, height: 10)
                        Text(part.id).font(.subheadline)
                        Spacer(minLength: 4)
                        Text(storage.breakdown == nil ? "…" : part.size.bytes).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func arc(_ end: Double, _ color: Color) -> some View {
        Circle().trim(from: 0, to: end)
            .stroke(color, style: StrokeStyle(lineWidth: 13, lineCap: end < 1 ? .round : .butt))
            .rotationEffect(.degrees(-90))
            .animation(.smooth, value: end)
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
    let url: URL
    var id: URL { url }
}
