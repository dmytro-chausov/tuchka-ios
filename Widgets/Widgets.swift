import CloudCore
import SwiftUI
import WidgetKit

@main
struct CloudWidgets: WidgetBundle {
    var body: some Widget {
        SpaceWidget()
        RecentWidget()
        ScanWidget()
    }
}

private let green = Color(red: 0.07, green: 0.84, blue: 0.58)

struct SpaceEntry: TimelineEntry {
    let date: Date
    var used: Int64?
    var total: Int64?
}

struct SpaceProvider: TimelineProvider {
    func placeholder(in context: Context) -> SpaceEntry { SpaceEntry(date: .now, used: 120_000_000_000, total: nil) }

    func getSnapshot(in context: Context, completion: @escaping (SpaceEntry) -> Void) {
        if context.isPreview { return completion(placeholder(in: context)) }
        Task { completion(await Self.load()) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SpaceEntry>) -> Void) {
        Task { completion(Timeline(entries: [await Self.load()], policy: .after(.now.addingTimeInterval(3600)))) }
    }

    private static func load() async -> SpaceEntry {
        let info = try? await SharedLogin.read()?.client()?.userInfo()
        return SpaceEntry(date: .now, used: info?.used, total: info?.total)
    }
}

struct SpaceWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "space", provider: SpaceProvider()) { SpaceFace(entry: $0) }
            .configurationDisplayName(tr("Место"))
            .description(tr("Сколько занято на сервере."))
            .supportedFamilies([.systemSmall, .accessoryRectangular, .accessoryInline])
    }
}

private struct SpaceFace: View {
    @Environment(\.widgetFamily) private var family
    let entry: SpaceEntry

    private var limit: String { entry.total.map { tr("из ") + $0.bytes } ?? tr("Безлимитно") }

    var body: some View {
        Group {
            if let used = entry.used {
                switch family {
                case .accessoryInline: Label(used.bytes, systemImage: "cloud")
                case .accessoryRectangular:
                    VStack(alignment: .leading) {
                        Label(tr("Занято"), systemImage: "cloud").font(.caption)
                        Text(used.bytes).font(.headline)
                        Text(limit).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                default:
                    VStack(alignment: .leading, spacing: 4) {
                        Image(systemName: "cloud.fill").font(.title2).foregroundStyle(green)
                        Spacer()
                        Text(tr("Занято")).font(.footnote).foregroundStyle(.secondary)
                        Text(used.bytes).font(.title2.bold()).minimumScaleFactor(0.6).lineLimit(1)
                        Text(limit).font(.footnote).foregroundStyle(.secondary)
                        if let total = entry.total, total > 0 { ProgressView(value: min(Double(used) / Double(total), 1)).tint(green) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { Text(tr("Нет связи с сервером")).font(.footnote).foregroundStyle(.secondary) }
        }
        .containerBackground(.background, for: .widget)
    }
}

struct RecentEntry: TimelineEntry {
    let date: Date
    var items: [RemoteItem]?
}

struct RecentProvider: TimelineProvider {
    func placeholder(in context: Context) -> RecentEntry {
        RecentEntry(date: .now, items: [tr("Отчёт.xlsx"), tr("Билеты.pdf"), tr("Дача.jpg")].map { RemoteItem(path: $0, isFolder: false, modified: .now) })
    }

    func getSnapshot(in context: Context, completion: @escaping (RecentEntry) -> Void) {
        if context.isPreview { return completion(placeholder(in: context)) }
        Task { completion(await Self.load()) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RecentEntry>) -> Void) {
        Task { completion(Timeline(entries: [await Self.load()], policy: .after(.now.addingTimeInterval(1800)))) }
    }

    private static func load() async -> RecentEntry {
        guard let login = SharedLogin.read(), let client = login.client(), let items = try? await client.recent(limit: 40) else { return RecentEntry(date: .now) }
        return RecentEntry(date: .now, items: Array(items.filter { login.shows($0.path) }.prefix(8)))
    }
}

struct RecentWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "recent", provider: RecentProvider()) { RecentFace(entry: $0) }
            .configurationDisplayName(tr("Недавние файлы"))
            .description(tr("Что менялось на сервере последним."))
            .supportedFamilies([.systemMedium, .systemLarge])
    }
}

private struct RecentFace: View {
    @Environment(\.widgetFamily) private var family
    let entry: RecentEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(tr("Недавние"), systemImage: "clock").font(.footnote.weight(.semibold)).foregroundStyle(green)
            if let items = entry.items {
                ForEach(items.prefix(family == .systemLarge ? 8 : 3)) { item in
                    HStack {
                        Text(item.name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(item.modified, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .privacySensitive()
                }
                if items.isEmpty { Text(tr("Пока пусто")).foregroundStyle(.secondary) }
            } else { Text(tr("Нет связи с сервером")).font(.footnote).foregroundStyle(.secondary) }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .containerBackground(.background, for: .widget)
    }
}

struct ScanProvider: TimelineProvider {
    struct Entry: TimelineEntry { let date: Date }
    func placeholder(in context: Context) -> Entry { Entry(date: .now) }
    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(Entry(date: .now)) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) { completion(Timeline(entries: [Entry(date: .now)], policy: .never)) }
}

struct ScanWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "scan", provider: ScanProvider()) { _ in ScanFace() }
            .configurationDisplayName(tr("Сканер"))
            .description(tr("Сразу открывает сканер документов."))
            .supportedFamilies([.systemSmall, .accessoryCircular])
    }
}

private struct ScanFace: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if family == .accessoryCircular { ZStack { AccessoryWidgetBackground(); Image(systemName: "doc.viewfinder").font(.title2) } }
            else {
                VStack(alignment: .leading) {
                    Image(systemName: "doc.viewfinder").font(.largeTitle).foregroundStyle(green)
                    Spacer()
                    Text(tr("Сканировать")).font(.headline)
                    Text(tr("PDF на сервер")).font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .containerBackground(.background, for: .widget)
        .widgetURL(URL(string: "nextcloudsync://scan"))
    }
}
