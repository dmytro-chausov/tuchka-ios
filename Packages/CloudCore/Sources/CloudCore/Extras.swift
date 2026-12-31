import Foundation

extension CloudClient {
    /// Фото и видео, снятые в этот же день в прошлые годы, новые сверху. Снимок датируется временем файла: при загрузке оно равно времени съёмки.
    public func onThisDay(_ day: Date = .now, years: Int = 20, in folder: String = "", calendar: Calendar = .current, limit: Int = 200) async throws -> [RemoteItem] {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        let ranges = (1...max(1, years)).compactMap { back -> String? in
            // 29 февраля есть не в каждом году.
            let wanted = DateComponents(year: parts.year! - back, month: parts.month, day: parts.day)
            guard let start = calendar.date(from: wanted), calendar.component(.day, from: start) == parts.day,
                  let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
            func compare(_ sign: String, _ date: Date) -> String {
                "<d:\(sign)><d:prop><d:getlastmodified/></d:prop><d:literal>\(date.formatted(.iso8601))</d:literal></d:\(sign)>"
            }
            return "<d:and>\(compare("gte", start))\(compare("lt", end))</d:and>"
        }
        guard !ranges.isEmpty else { return [] }
        let dates = ranges.count == 1 ? ranges[0] : "<d:or>\(ranges.joined())</d:or>"
        let kinds = "<d:or>\(Self.like("getcontenttype", "image/%"))\(Self.like("getcontenttype", "video/%"))</d:or>"
        return try await search(where: "<d:and>\(kinds)\(dates)</d:and>", select: Self.properties, in: folder, offset: 0, limit: limit)
    }

    /// Вся музыка на сервере.
    public func music(page: Int = 1000) async throws -> [RemoteItem] {
        var result: [RemoteItem] = [], seen = Set<String>(), offset = 0
        while true {
            let found = try await search(where: Self.like("getcontenttype", "audio/%"), select: Self.properties, offset: offset, limit: page)
            let new = found.filter { seen.insert($0.id).inserted }
            result += new
            offset += found.count
            if found.count < page || new.isEmpty { return result }
        }
    }

    // MARK: Контакты

    private func bookURL(_ book: String) -> URL {
        url("remote.php/dav/addressbooks/users/\(RemotePath.encode(component: account.userID))/\(RemotePath.encode(component: book))")
    }

    /// Создаёт адресную книгу, если её ещё нет.
    public func ensureAddressBook(_ book: String, title: String) async throws {
        do {
            try await send(request("MKCOL", bookURL(book), headers: ["Content-Type": "application/xml"], body: """
            <?xml version="1.0"?><d:mkcol xmlns:d="DAV:" xmlns:card="urn:ietf:params:xml:ns:carddav"><d:set><d:prop>\
            <d:resourcetype><d:collection/><card:addressbook/></d:resourcetype><d:displayname>\(title.xmlEscaped)</d:displayname>\
            </d:prop></d:set></d:mkcol>
            """))
        } catch CloudError.alreadyExists {}
    }

    /// - Parameter id: постоянный номер контакта, под ним он обновляется.
    public func saveContact(_ card: String, id: String, in book: String) async throws {
        let safe = String(id.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") ? $0 : "-" })
        try await send(request("PUT", bookURL(book).appending(path: safe + ".vcf"), headers: ["Content-Type": "text/vcard; charset=utf-8"],
                               body: Self.withIdentifier(card, safe)))
    }

    /// Карточка с iPhone приходит без UID, а сервер по нему узнаёт контакт.
    static func withIdentifier(_ card: String, _ id: String) -> String {
        var lines = card.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard !lines.contains(where: { $0.hasPrefix("UID:") }), let version = lines.firstIndex(where: { $0.hasPrefix("VERSION:") }) else { return card }
        lines.insert("UID:" + id, at: version + 1)
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}
