import CloudCore
import Contacts
import SwiftUI

/// Копия контактов iPhone в отдельной адресной книге на сервере. На iPhone ничего не меняет.
@MainActor @Observable
final class ContactsBackup {
    private struct State: Codable {
        var enabled = false
        /// Отпечаток последней отправленной карточки.
        var sent: [String: String] = [:]
        var last: Date?
    }

    private var state: State
    private(set) var progress: Double?
    private(set) var problem: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    private let client: CloudClient
    private let file: URL
    private static let book = "iphone-copy"

    init(client: CloudClient, folder: URL) {
        self.client = client
        file = folder.appending(path: "contacts.json")
        state = (try? JSONDecoder().decode(State.self, from: Data(contentsOf: file))) ?? State()
    }

    var isEnabled: Bool { state.enabled }
    var last: Date? { state.last }
    var count: Int { state.sent.count }

    func setEnabled(_ on: Bool) {
        state.enabled = on
        save()
        if on { start() } else { task?.cancel() }
    }

    /// Сама копия обновляется раз в сутки.
    func startAutomatic() { if state.enabled, state.last.map({ $0.timeIntervalSinceNow < -86_400 }) ?? true { start() } }

    func start() {
        guard state.enabled, task == nil else { return }
        problem = nil
        task = Task {
            defer { task = nil; progress = nil; save() }
            do {
                guard try await CNContactStore().requestAccess(for: .contacts) else { throw CNError(.authorizationDenied) }
                progress = 0
                let cards = try await Task.detached { try Self.cards() }.value
                try await client.ensureAddressBook(Self.book, title: tr("Контакты с iPhone"))
                for (index, card) in cards.enumerated() {
                    try Task.checkCancellation()
                    let mark = card.text.sha256
                    if state.sent[card.id] != mark {
                        try await client.saveContact(card.text, id: card.id, in: Self.book)
                        state.sent[card.id] = mark
                    }
                    progress = Double(index + 1) / Double(cards.count)
                }
                state.last = .now
            } catch is CNError {
                state.enabled = false
                problem = tr("Нет доступа к контактам. Его можно дать в настройках iPhone.")
            } catch { if !error.isCancellation { problem = error.russian } }
        }
    }

    func stop() { task?.cancel() }

    nonisolated private static func cards() throws -> [(id: String, text: String)] {
        let request = CNContactFetchRequest(keysToFetch: [CNContactVCardSerialization.descriptorForRequiredKeys()])
        var result: [(String, String)] = []
        try CNContactStore().enumerateContacts(with: request) { contact, _ in
            if let data = try? CNContactVCardSerialization.data(with: [contact]) { result.append((contact.identifier, String(decoding: data, as: UTF8.self))) }
        }
        return result
    }

    private func save() { try? JSONEncoder().encode(state).write(to: file, options: .atomic) }
}

struct ContactsBackupView: View {
    @Environment(Session.self) private var session

    var body: some View {
        let backup = session.contacts
        Form {
            Section {
                Toggle(tr("Копировать контакты"), isOn: Binding(get: { backup.isEnabled }, set: backup.setEnabled))
            } footer: {
                Text(tr("Контакты копируются в отдельную книгу «Контакты с iPhone» на вашем сервере, без фотографий. Удалённые на iPhone контакты в копии остаются. На самом iPhone ничего не меняется."))
            }
            if backup.isEnabled {
                Section {
                    LabeledContent(tr("В копии"), value: plural(backup.count, tr("контакт"), tr("контакта"), tr("контактов")))
                    if let date = backup.last { LabeledContent(tr("Обновлено"), value: date.formatted(.relative(presentation: .named))) }
                    if let progress = backup.progress { ProgressView(value: progress) } else { Button(tr("Обновить сейчас")) { backup.start() } }
                } footer: { Text(tr("Обновляется раз в сутки, когда вы открываете приложение.")) }
            }
            if let problem = backup.problem { Section { Text(problem) } }
        }
        .navigationTitle(tr("Копия контактов"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
