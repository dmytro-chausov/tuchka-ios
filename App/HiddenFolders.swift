import CloudCore
import LocalAuthentication
import SwiftUI

/// Папки, которых не видно в приложении, пока не введён пин-код. На сервере и в его веб-странице они остаются на месте.
@MainActor @Observable
final class HiddenFolders {
    struct Folder: Codable, Hashable, Identifiable {
        let id: String
        var path: String
    }

    private struct State: Codable {
        var folders: [Folder] = []
        var usesFaceID = true
        var mistakes = 0
        var blockedUntil: Date?
    }

    @ObservationIgnored var changed: () -> Void = {}
    private var state: State { didSet {
        if state.folders != oldValue.folders { changed() }
        try? JSONEncoder().encode(state).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    } }
    private(set) var isOpen = false { didSet { LockScreen.shared.concealsContent = isOpen } }
    private(set) var hasPIN: Bool
    /// Ждёт, пока человек придумает пин-код.
    var pending: RemoteItem?
    private let file: URL
    private let key: String

    init(account: String, folder: URL) {
        file = folder.appending(path: "hidden.json")
        key = account + "#hidden"
        state = (try? JSONDecoder().decode(State.self, from: Data(contentsOf: file))) ?? State()
        hasPIN = Keychain.password(for: account + "#hidden") != nil
    }

    var folders: [Folder] { state.folders.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending } }
    var usesFaceID: Bool {
        get { state.usesFaceID }
        set { state.usesFaceID = newValue }
    }
    var blockedUntil: Date? { state.blockedUntil.flatMap { $0 > .now ? $0 : nil } }

    func covers(_ path: String) -> Bool { state.folders.contains { $0.path == path || RemotePath.isInside(path, $0.path) } }

    func visible(_ items: [RemoteItem]) -> [RemoteItem] {
        guard !state.folders.isEmpty else { return items }
        let ids = Set(state.folders.map(\.id))
        return items.filter { !ids.contains($0.id) && !covers($0.path) }
    }

    /// Папку могли переименовать на сервере: узнаём её по номеру и запоминаем новое место.
    func notice(_ items: [RemoteItem]) {
        for item in items where item.isFolder {
            if let index = state.folders.firstIndex(where: { $0.id == item.id && $0.path != item.path }) { state.folders[index].path = item.path }
        }
    }

    func moved(_ from: String, to: String) {
        for index in state.folders.indices {
            let path = state.folders[index].path
            if path == from { state.folders[index].path = to }
            else if RemotePath.isInside(path, from) { state.folders[index].path = to + path.dropFirst(from.count) }
        }
    }

    func hide(_ item: RemoteItem) {
        guard hasPIN else { pending = item; return }
        guard !state.folders.contains(where: { $0.id == item.id }) else { return }
        state.folders.append(Folder(id: item.id, path: item.path))
    }

    func reveal(_ folder: Folder) { state.folders.removeAll { $0.id == folder.id } }

    func setPIN(_ pin: String) throws {
        try Keychain.save(pin, for: key)
        hasPIN = true
        state.mistakes = 0
        state.blockedUntil = nil
        if let item = pending {
            pending = nil
            hide(item)
        }
    }

    /// После пяти ошибок подряд ввод закрывается, с каждой следующей надольше.
    func unlock(pin: String) -> Bool {
        guard blockedUntil == nil else { return false }
        if pin == Keychain.password(for: key) {
            state.mistakes = 0
            isOpen = true
            return true
        }
        state.mistakes += 1
        if state.mistakes >= 5 { state.blockedUntil = .now.addingTimeInterval(min(3600, 30 * pow(2, Double(state.mistakes - 5)))) }
        return false
    }

    func unlockWithFaceID() async {
        guard hasPIN, usesFaceID, !isOpen else { return }
        let context = LAContext()
        context.localizedFallbackTitle = ""
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return }
        if (try? await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: tr("Открыть скрытые папки"))) == true { isOpen = true }
    }

    func lock() { if isOpen { isOpen = false } }

    /// Забытый пин-код сбрасывает только новый вход с паролем от сервера.
    func forgetPIN() { Keychain.remove(key) }
}

struct PINPad: View {
    let title: String
    var note: String?
    var disabled = false
    let done: (String) -> Bool
    @State private var pin = ""
    @State private var shakes = 0

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.title2.bold()).multilineTextAlignment(.center)
            HStack(spacing: 20) {
                ForEach(0..<4, id: \.self) { index in
                    Circle().fill(index < pin.count ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary)).frame(width: 15, height: 15)
                }
            }
            .modifier(Shake(animatableData: CGFloat(shakes)))
            .padding(.vertical, 26)
            .accessibilityElement()
            .accessibilityLabel(tr("Введено цифр: \(pin.count) из 4"))
            Text(note ?? " ").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(minHeight: 36, alignment: .top)
            Grid(horizontalSpacing: 24, verticalSpacing: 14) {
                ForEach([[1, 2, 3], [4, 5, 6], [7, 8, 9]], id: \.self) { row in GridRow { ForEach(row, id: \.self) { key(String($0)) } } }
                GridRow {
                    Color.clear.frame(width: 76, height: 76)
                    key("0")
                    Button { if !pin.isEmpty { pin.removeLast() } } label: { Image(systemName: "delete.left").font(.title2).frame(width: 76, height: 76).contentShape(.circle) }
                        .buttonStyle(.plain).accessibilityLabel(tr("Стереть"))
                }
            }
            .disabled(disabled)
            .opacity(disabled ? 0.4 : 1)
        }
        .padding(24)
    }

    private func key(_ digit: String) -> some View {
        Button {
            guard pin.count < 4 else { return }
            pin += digit
            guard pin.count == 4 else { return }
            let entered = pin
            Task {
                try? await Task.sleep(for: .milliseconds(120))
                if !done(entered) { withAnimation(.linear(duration: 0.35)) { shakes += 1 } }
                pin = ""
            }
        } label: {
            Text(digit).font(.system(size: 31, weight: .regular)).frame(width: 76, height: 76)
                .background(Color(uiColor: .secondarySystemFill), in: .circle)
        }
        .buttonStyle(.plain)
    }

    private struct Shake: GeometryEffect {
        var animatableData: CGFloat
        func effectValue(size: CGSize) -> ProjectionTransform { ProjectionTransform(CGAffineTransform(translationX: 9 * sin(animatableData * .pi * 6), y: 0)) }
    }
}

/// Новый пин-код: придумать и повторить.
struct PINSetup: View {
    @Environment(HiddenFolders.self) private var hidden
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var first: String?
    @State private var mismatch = false

    var body: some View {
        NavigationStack {
            ScrollView {
                PINPad(title: first == nil ? tr("Придумайте пин-код") : tr("Повторите пин-код"),
                       note: mismatch ? tr("Коды не совпали, начните сначала.") : tr("Скрытые папки открываются на вкладке «Аккаунт» по этому коду.")) { pin in
                    guard let expected = first else {
                        first = pin
                        mismatch = false
                        return true
                    }
                    guard pin == expected else {
                        first = nil
                        mismatch = true
                        return false
                    }
                    do { try hidden.setPIN(pin); dismiss() } catch { app.show(error) }
                    return true
                }
                .id(first)
                .frame(maxWidth: .infinity)
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(tr("Отменить")) { hidden.pending = nil; dismiss() } } }
        }
    }
}

struct HiddenFoldersView: View {
    @Environment(HiddenFolders.self) private var hidden
    @Environment(AppSettings.self) private var settings
    let push: (FilesRoute) -> Void
    @State private var wrong = false
    @State private var changing = false

    var body: some View {
        @Bindable var hidden = hidden
        Group {
            if !hidden.hasPIN {
                ContentUnavailableView {
                    Label(tr("Скрытые папки"), systemImage: "eye.slash")
                } description: {
                    Text(tr("Придумайте пин-код. Потом зажмите папку на вкладке «Файлы» и выберите «Скрыть»."))
                } actions: {
                    Button(tr("Придумать пин-код")) { changing = true }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).controlSize(.large)
                }
            } else if hidden.isOpen {
                List {
                    ForEach(hidden.folders) { folder in
                        Button { push(.hidden(folder.path)) } label: {
                            HStack(spacing: 16) {
                                FolderIcon(accent: settings.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(RemotePath.name(folder.path)).font(.body.weight(.semibold)).lineLimit(1)
                                    let parent = RemotePath.parent(folder.path)
                                    if !parent.isEmpty { Text(parent).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 46).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .swipeActions { Button(tr("Показать"), systemImage: "eye") { hidden.reveal(folder) }.tint(settings.accent.bottom) }
                        .contextMenu { Button(tr("Больше не скрывать"), systemImage: "eye") { hidden.reveal(folder) } }
                    }
                    Section {
                        Toggle(tr("Открывать по Face ID"), isOn: $hidden.usesFaceID)
                        Button(tr("Сменить пин-код")) { changing = true }
                    } footer: {
                        Text(tr("Чтобы скрыть папку, зажмите её на вкладке «Файлы». Чтобы вернуть, смахните её здесь влево. Папки скрыты только в этом приложении, на веб-странице сервера их видно."))
                    }
                }
                .overlay(alignment: .top) {
                    if hidden.folders.isEmpty { Text(tr("Скрытых папок пока нет")).foregroundStyle(.secondary).padding(.top, 220) }
                }
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    ScrollView {
                        PINPad(title: tr("Введите пин-код"), note: note, disabled: hidden.blockedUntil != nil) { pin in
                            let ok = hidden.unlock(pin: pin)
                            wrong = !ok
                            return ok
                        }
                        .frame(maxWidth: .infinity)
                        if hidden.usesFaceID, LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) {
                            Button(tr("Открыть по Face ID"), systemImage: "faceid") { Task { await hidden.unlockWithFaceID() } }
                        }
                    }
                }
                .task { await hidden.unlockWithFaceID() }
            }
        }
        .navigationTitle(tr("Скрытые папки"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $changing) { PINSetup() }
    }

    private var note: String? {
        if let date = hidden.blockedUntil { return tr("Слишком много ошибок. Попробуйте через \(plural(Int(date.timeIntervalSinceNow.rounded(.up)), tr("секунду"), tr("секунды"), tr("секунд"))).") }
        return wrong ? tr("Неверный код. Если забыли его, выйдите из аккаунта и войдите снова.") : nil
    }
}
