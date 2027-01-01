import CloudCore
import SwiftUI

/// Всё, что сейчас передаётся, одним числом: «3 из 12».
@MainActor
struct TransferSummary {
    private(set) var total = 0
    private(set) var passed = 0
    private(set) var name: String?
    private(set) var sendsOnly = true
    private var part = 0.0

    init(_ session: Session) {
        if let item = session.uploads.current { add(session.uploads.total, session.uploads.passed, item.name, session.uploads.progress) }
        let photos = session.photos
        if photos.isRunning, let name = photos.currentName, photos.total > 0 { add(photos.total, photos.total - photos.remaining, name, photos.progress) }
        for pair in session.sync.pairs {
            guard case .running(let value?) = session.sync.status[pair.id], value.total > 0 else { continue }
            sendsOnly = false
            add(value.total, value.done, value.current, 0)
        }
        if let name = session.offline.current {
            sendsOnly = false
            add(session.offline.total, session.offline.passed, name, session.offline.progress)
        }
    }

    private mutating func add(_ total: Int, _ passed: Int, _ name: String, _ part: Double) {
        self.total += total
        self.passed += passed
        self.name = self.name ?? name
        self.part += part
    }

    var isActive: Bool { total > 0 && passed < total }
    var fraction: Double { min(1, (Double(passed) + part) / Double(max(total, 1))) }
    var title: String {
        if total == 1 { return sendsOnly ? tr("Отправляю файл") : tr("Передаю файл") }
        let number = min(passed + 1, total)
        return sendsOnly ? tr("Отправляю \(number) из \(total)") : tr("Передаю \(number) из \(total)")
    }
}

/// Полоска над вкладками: видна, где бы человек ни был. По нажатию открывается список.
struct TransferBar: ViewModifier {
    @Environment(Session.self) private var session
    @State private var open = false

    private enum Kind: Equatable { case active, failed(Int), sent(Int) }

    func body(content: Content) -> some View {
        let summary = TransferSummary(session)
        let kind: Kind? = summary.isActive ? .active : session.uploads.failures > 0 ? .failed(session.uploads.failures) : session.uploads.justSent.map(Kind.sent)
        content
            .safeAreaInset(edge: .bottom) {
                if let kind {
                    Button { open = true } label: { label(kind, summary) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("transfers")
                        .padding(.horizontal, 16).padding(.bottom, 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.smooth, value: kind)
            .sheet(isPresented: $open) {
                NavigationStack {
                    TransfersView().toolbar { ToolbarItem(placement: .confirmationAction) { Button(tr("Готово")) { open = false } } }
                }
            }
    }

    private func label(_ kind: Kind, _ summary: TransferSummary) -> some View {
        HStack(spacing: 14) {
            switch kind {
            case .active:
                ProgressRing(value: summary.fraction).frame(width: 28, height: 28)
                text(summary.title, [summary.name, summary.fraction.formatted(.percent.precision(.fractionLength(0)))].compactMap { $0 }.joined(separator: " · "))
            case .failed(let count):
                Image(systemName: "exclamationmark.circle.fill").font(.title2).foregroundStyle(.orange)
                text(tr("Не отправлено: \(plural(count, tr("файл"), tr("файла"), tr("файлов")))"), tr("Нажмите, чтобы повторить"))
            case .sent(let count):
                Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.tint)
                text(tr("Отправлено: \(plural(count, tr("файл"), tr("файла"), tr("файлов")))"), tr("Всё на сервере"))
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.up").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(.regularMaterial, in: .capsule)
        .contentShape(.capsule)
    }

    private func text(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.subheadline.weight(.semibold)).monospacedDigit()
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).monospacedDigit()
        }
    }
}

/// Список передач: что идёт, что ждёт и что не получилось.
struct TransfersView: View {
    @Environment(Session.self) private var session

    private var uploads: UploadQueue { session.uploads }
    private var photos: PhotoUploader { session.photos }
    private var syncing: [(pair: SyncPair, value: SyncProgress)] {
        session.sync.pairs.compactMap { pair in
            if case .running(let value?) = session.sync.status[pair.id], value.total > 0 { (pair, value) } else { nil }
        }
    }

    var body: some View {
        let summary = TransferSummary(session)
        List {
            if summary.isActive {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(summary.title).font(.title3.bold())
                            Spacer()
                            Text(summary.fraction.formatted(.percent.precision(.fractionLength(0)))).foregroundStyle(.secondary)
                        }
                        .monospacedDigit()
                        ProgressView(value: summary.fraction)
                    }
                    .padding(.vertical, 6)
                }
            }
            files(tr("Не отправлено"), uploads.items.filter(\.hasFailed)) {
                Button(tr("Повторить"), systemImage: "arrow.clockwise") { uploads.retry() }
            }
            files(tr("Файлы"), uploads.items.filter { $0.state == .sending || $0.state == .waiting }) {
                Button(tr("Остановить"), systemImage: "xmark", role: .destructive) { uploads.stop() }
            }
            if photos.isRunning, let name = photos.currentName, photos.total > 0 {
                Section(tr("Автозагрузка фото")) { row(name, tr("\(photos.total - photos.remaining + 1) из \(photos.total)"), photos.progress) }
            }
            if photos.handedOverCount > 0 {
                Section { LabeledContent(tr("iPhone отправляет сам"), value: photos.handedOverCount.formatted()) } footer: {
                    Text(tr("Эти снимки iOS дошлёт в фоне, даже если закрыть приложение."))
                }
            }
            if !syncing.isEmpty {
                Section(tr("Папки")) {
                    ForEach(syncing, id: \.pair.id) { row($0.pair.local, tr("\($0.value.done) из \($0.value.total): \($0.value.current)"), Double($0.value.done) / Double($0.value.total)) }
                }
            }
            if let name = session.offline.current {
                Section(tr("Скачиваю на iPhone")) { row(name, tr("\(min(session.offline.passed + 1, session.offline.total)) из \(session.offline.total)"), session.offline.progress) }
            }
            files(tr("Отправлено"), uploads.items.filter { $0.state == .done }.reversed()) {
                Button(tr("Очистить"), systemImage: "checkmark") { uploads.clear() }
            }
        }
        .overlay {
            if !summary.isActive, uploads.items.isEmpty, photos.handedOverCount == 0 {
                ContentUnavailableView(tr("Сейчас ничего не передаётся"), systemImage: "arrow.up.arrow.down", description: Text(tr("Здесь видно, какие файлы отправляются и сколько осталось.")))
            }
        }
        .navigationTitle(tr("Передачи"))
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func files(_ title: String, _ items: [UploadQueue.Item], @ViewBuilder action: () -> some View) -> some View {
        if !items.isEmpty {
            Section("\(title): \(items.count)") {
                action()
                ForEach(items) { item in
                    file(item).swipeActions { if item.state != .sending { Button(tr("Убрать"), systemImage: "minus.circle") { uploads.forget(item) }.tint(.gray) } }
                }
            }
        }
    }

    @ViewBuilder private func file(_ item: UploadQueue.Item) -> some View {
        let size = item.size?.bytes
        switch item.state {
        case .sending:
            row(item.name, item.size.map { tr("\(Int64(Double($0) * uploads.progress).bytes) из \($0.bytes)") } ?? tr("Готовлю файл"), uploads.progress)
        case .waiting: line(item.name, size ?? tr("В очереди"), "clock", .secondary)
        case .done: line(item.name, [size, item.folder.isEmpty ? nil : item.folder].compactMap { $0 }.joined(separator: ", "), "checkmark.circle.fill", .green)
        case .failed(let problem, _): line(item.name, problem, "exclamationmark.circle.fill", .orange)
        }
    }

    private func line(_ name: String, _ detail: String, _ symbol: String, _ color: Color) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(1).truncationMode(.middle)
                if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            }
        }
    }

    private func row(_ name: String, _ detail: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).lineLimit(1).truncationMode(.middle)
            ProgressView(value: min(1, max(0, value)))
            Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
        }
        .padding(.vertical, 2)
    }
}
