import Foundation
import Testing
@testable import CloudCore

private let environment = ProcessInfo.processInfo.environment

/// Проверки на настоящем сервере. Включаются переменными NC_URL, NC_USER, NC_PASSWORD.
@Suite(.enabled(if: environment["NC_URL"] != nil), .serialized)
struct ServerTests {
    let client: CloudClient
    let folder = "тест & 100% +#\(UUID().uuidString.prefix(6))"
    let work = FileManager.default.temporaryDirectory.appending(path: "tuchka-\(UUID().uuidString)")

    init() throws {
        let account = Account(server: URL(string: environment["NC_URL"]!)!, loginName: environment["NC_USER"]!,
                              userID: environment["NC_USER"]!, displayName: "")
        client = CloudClient(account: account, password: environment["NC_PASSWORD"]!, userAgent: "Tuchka-test")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func put(_ text: String, _ path: String) async throws {
        let url = work.appending(path: UUID().uuidString)
        try write(text, url)
        _ = try await client.upload(url, to: path)
    }
    func read(_ url: URL) throws -> String { String(decoding: try Data(contentsOf: url), as: UTF8.self) }
    func engine(_ local: URL, _ name: String) -> SyncEngine {
        SyncEngine(client: client, remoteRoot: folder, localRoot: local, stateFile: work.appending(path: "state-\(name)/s.json"))
    }

    @Test func fileOperations() async throws {
        try await client.ensureFolder(folder + "/вложенная/ещё")
        try await put("привет", folder + "/a+b & c.txt")
        let children = try await client.list(folder).children
        #expect(Set(children.map(\.name)) == ["вложенная", "a+b & c.txt"])
        let item = try #require(children.first { !$0.isFolder })
        #expect(item.size == 12 && !item.etag.isEmpty && !item.fileID.isEmpty)

        try await client.setFavorite(item.path, true)
        #expect(try await client.favorites().contains { $0.path == item.path })
        #expect(try await client.search("a+b & c").contains { $0.path == item.path })
        try await client.move(item.path, to: folder + "/вложенная/новое.txt")
        await #expect(throws: CloudError.notFound) { try await client.item(at: item.path) }

        let source = work.appending(path: "x"); try write("x", source)
        await #expect(throws: CloudError.changedOnServer) {
            _ = try await client.upload(source, to: folder + "/вложенная/новое.txt", overwrite: .never)
        }
        await #expect(throws: CloudError.changedOnServer) {
            _ = try await client.upload(source, to: folder + "/вложенная/новое.txt", overwrite: .ifMatches("старый"))
        }
        let link = try await client.createPublicLink(folder + "/вложенная/новое.txt")
        #expect(link.path.contains("/s/"))
        let info = try await client.userInfo()
        #expect(info.id == client.account.userID)
        // Квоту задаёт сервер; без неё места выделено безлимитно.
        #expect(info.total == ProcessInfo.processInfo.environment["NC_QUOTA"].flatMap { Int64($0) })
        try await client.delete(folder)
    }

    @Test func chunkedUpload() async throws {
        try await client.ensureFolder(folder)
        let source = work.appending(path: "big"), back = work.appending(path: "back")
        var data = Data(count: 23 * 1024 * 1024)
        for i in stride(from: 0, to: data.count, by: 4099) { data[i] = UInt8(truncatingIfNeeded: i / 4099) }
        try data.write(to: source)
        let result = try await client.upload(source, to: folder + "/большой файл.bin", modified: Date(timeIntervalSince1970: 1_600_000_000), overwrite: .never)
        let item = try await client.item(at: folder + "/большой файл.bin")
        #expect(item.etag == result.etag && item.modified == Date(timeIntervalSince1970: 1_600_000_000))
        try await client.download(item.path, to: back)
        #expect(try Data(contentsOf: back) == data)
        await #expect(throws: CloudError.changedOnServer) { _ = try await client.upload(source, to: item.path, overwrite: .never) }
        try await client.delete(folder)
    }

    @Test func mediaAndUniqueNames() async throws {
        try await client.ensureFolder(folder)
        let source = work.appending(path: "p"); try write("12345", source)
        let before = try await client.storageBreakdown()
        #expect(try await client.uploadKeepingBoth(source, name: "a.jpg", to: folder) == folder + "/a.jpg")
        #expect(try await client.uploadKeepingBoth(source, name: "a.jpg", to: folder) == folder + "/a (2).jpg")
        #expect(try await client.uploadKeepingBoth(source, name: "a.jpg", to: folder, skipIdentical: true) == folder + "/a.jpg")
        #expect(try await client.storageBreakdown().photos == before.photos + 10)
        #expect(try await client.storageBreakdown(page: 2).photos == before.photos + 10)
        let first = try await client.media(limit: 1), second = try await client.media(offset: 1, limit: 1)
        #expect(first.count == 1 && second.count == 1 && first != second)
        #expect(try await client.item(at: folder).childCount == 2)
        try await client.delete(folder)
    }

    @Test func wrongPassword() async {
        let bad = CloudClient(account: client.account, password: "нет", userAgent: "Tuchka-test")
        await #expect(throws: CloudError.unauthorized) { try await bad.list("") }
    }

    @Test func loginFlowWaitsAndCancels() async throws {
        let flow = LoginFlow(userAgent: "Tuchka-test")
        let ticket = try await flow.start(server: client.account.server)
        #expect(ticket.loginPage.host == client.account.server.host)
        let waiting = Task { try await flow.wait(for: ticket, interval: .milliseconds(100)) }
        try await Task.sleep(for: .seconds(1))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
    }

    /// Два «телефона» и сервер проходят через правки, удаления и конфликт.
    @Test func twoWaySync() async throws {
        try await client.ensureFolder(folder + "/папка")
        try await put("один", folder + "/1.txt")
        try await put("два", folder + "/папка/2.txt")
        let a = work.appending(path: "A"), b = work.appending(path: "B")
        let ea = engine(a, "a"), eb = engine(b, "b")

        #expect(try await ea.run().downloaded == 2)
        _ = try await eb.run()
        #expect(try read(a.appending(path: "папка/2.txt")) == "два")
        #expect(try await ea.run().isEmpty)

        // Правка и новый файл в новой папке доходят до второго телефона.
        try write("один, правка", a.appending(path: "1.txt"))
        try write("новый", a.appending(path: "свежая/глубже/3.txt"))
        #expect(try await ea.run().uploaded == 2)
        #expect(try await eb.run().downloaded == 2)
        #expect(try read(b.appending(path: "1.txt")) == "один, правка")
        #expect(try read(b.appending(path: "свежая/глубже/3.txt")) == "новый")

        // Одновременная правка: обе версии живы на обоих телефонах.
        try write("версия A", a.appending(path: "1.txt"))
        try write("версия Б", b.appending(path: "1.txt"))
        _ = try await ea.run()
        let report = try await eb.run()
        #expect(report.conflicts.count == 1 && report.failures.isEmpty)
        #expect(try read(b.appending(path: "1.txt")) == "версия A")
        let copy = try #require(report.conflicts.first)
        #expect(try read(b.appending(path: copy)) == "версия Б")
        _ = try await ea.run()
        #expect(try read(a.appending(path: copy)) == "версия Б")

        // Удаление папки на одном телефоне доходит до другого.
        try FileManager.default.removeItem(at: a.appending(path: "папка"))
        #expect(try await ea.run().deletedRemotely == 1)
        #expect(try await eb.run().deletedLocally == 1)
        #expect(!FileManager.default.fileExists(atPath: b.appending(path: "папка").path))

        // Потеря состояния не удаляет и не дублирует файлы.
        let fresh = try await engine(a, "fresh").run()
        #expect(fresh.conflicts.isEmpty && fresh.uploaded == 0 && fresh.deletedRemotely == 0 && fresh.deletedLocally == 0)
        #expect(try LocalScanner.scan(a).keys.sorted() == LocalScanner.scan(b).keys.sorted())
        try await client.delete(folder)
    }

    @Test func emptiedPhoneFolderDoesNotWipeServer() async throws {
        try await client.ensureFolder(folder)
        for i in 0..<6 { try await put("\(i)", folder + "/\(i).txt") }
        let a = work.appending(path: "A"), e = engine(a, "a")
        _ = try await e.run()
        for i in 0..<6 { try FileManager.default.removeItem(at: a.appending(path: "\(i).txt")) }
        await #expect(throws: SyncError.tooManyDeletions(local: 0, remote: 6)) { try await e.run() }
        #expect(try await client.list(folder).children.count == 6)
        #expect(try await e.run(allowMassDeletion: true).deletedRemotely == 6)
        try FileManager.default.removeItem(at: a)
        try await client.delete(folder)
        await #expect(throws: (any Error).self) { try await e.run() }
    }

    @Test func documentEditors() async throws {
        let editors = try await client.editors()
        let creator = try #require(editors.creators.first)
        let path = "правка & \(UUID().uuidString.prefix(6)).\(creator.extension)"
        let page = try await client.createDocument(path, with: creator)
        #expect(page.absoluteString.contains("directEditing"))
        let item = try await client.item(at: path)
        let editor = try #require(editors.editor(for: item.contentType))
        #expect(try await client.editingPage(path, editor: editor.id) != page)
        await #expect(throws: CloudError.forbidden) { try await client.createDocument(path, with: creator) }
        try await client.delete(path)
    }

    @Test func trashVersionsCommentsShares() async throws {
        let root = "Проверка истории \(UUID().uuidString.prefix(6))"
        try await client.createFolder(root)
        let path = root + "/план 100% + ещё.txt"
        try await put("первая", path)
        try await Task.sleep(for: .seconds(2))
        try await put("вторая версия", path)
        let file = try await client.item(at: path)

        #expect(try await client.recent(limit: 20).contains { $0.path == path && !$0.isFolder })

        let old = try await client.versions(of: file)
        #expect(old.count == 1)
        if let version = old.first {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try await client.download(version, of: file, to: copy)
            #expect(try read(copy) == "первая")
            try await client.restore(version, of: file)
            try await client.download(path, to: copy)
            #expect(try read(copy) == "первая")
        }

        try await client.addComment("Привет, \"кавычки\" & <теги>", on: file)
        let comments = try await client.comments(on: file)
        #expect(comments.map(\.text) == ["Привет, \"кавычки\" & <теги>"])
        #expect(comments.first.map { abs($0.created.timeIntervalSinceNow) < 120 } == true)
        if let comment = comments.first { try await client.deleteComment(comment, on: file) }
        #expect(try await client.comments(on: file).isEmpty)

        let link = try await client.createLink(path)
        #expect(link.kind == .link && link.link != nil && !link.hasPassword)
        var changes = ShareChanges()
        changes.password = "Слож+ный пароль 71!"
        changes.expires = "2099-01-31"
        changes.label = "Для бухгалтера"
        changes.hidesDownload = true
        changes.permissions = .edit(folder: false)
        try await client.update(link, changes)
        let changed = try #require(try await client.shares(of: path).first)
        #expect(changed.hasPassword && changed.expires == "2099-01-31" && changed.label == "Для бухгалтера" && changed.hidesDownload)
        #expect(changed.permissions.contains(.update))
        #expect(try await client.allShares(withMe: false).contains { $0.id == link.id && $0.path == path })
        var cleared = ShareChanges()
        cleared.password = ""
        cleared.expires = ""
        try await client.update(link, cleared)
        let plain = try #require(try await client.shares(of: path).first)
        #expect(!plain.hasPassword && plain.expires == nil)
        try await client.remove(link)
        #expect(try await client.shares(of: path).isEmpty)

        let friend = try #require(try await client.shareTargets("friend", folder: true).first { $0.value == "friend" })
        let shared = try await client.share(root, with: friend, permissions: .edit(folder: true))
        #expect(shared.kind == .user && shared.isFolder && !shared.recipient.isEmpty)
        #expect(try await client.allShares(withMe: true).allSatisfy { $0.id != shared.id })
        try await client.remove(shared)

        try await client.delete(path)
        let removed = try #require(try await client.trash().first { $0.originalPath == path })
        #expect(removed.name == RemotePath.name(path) && !removed.isFolder && abs(removed.deleted.timeIntervalSinceNow) < 120)
        try await client.restore(removed)
        #expect(try await client.item(at: path).size > 0)
        try await client.delete(root)
        let folder = try #require(try await client.trash().first { $0.originalPath == root })
        #expect(folder.isFolder)
        try await client.deleteForever(folder)
        #expect(try await client.trash().allSatisfy { $0.id != folder.id })
    }

    @Test func activityStatusAlbumsPlaces() async throws {
        let first = try await client.activity(limit: 3)
        #expect((1...3).contains(first.count) && first.allSatisfy { !$0.subject.isEmpty && $0.date > .distantPast })
        let next = try await client.activity(before: first.last?.id, limit: 3)
        #expect(next.allSatisfy { $0.id < first.last!.id })
        #expect(try await client.activity(before: 1, limit: 3).isEmpty)

        let waiting = try await client.notifications()
        for one in waiting { try await client.dismiss(one) }
        #expect(try await client.notifications().isEmpty)

        let until = Date(timeIntervalSinceNow: 3600)
        try await client.setStatus(UserStatus(kind: .dnd, icon: "🎧", message: "Слушаю & работаю + думаю", clearAt: until))
        let status = try #require(try await client.userStatus())
        #expect(status.kind == .dnd && status.icon == "🎧" && status.message == "Слушаю & работаю + думаю")
        #expect(abs(status.clearAt!.timeIntervalSince(until)) < 2)
        try await client.setStatus(UserStatus(kind: .online))
        #expect(try await client.userStatus()?.message == nil)

        let name = "Отпуск \(UUID().uuidString.prefix(6))"
        try await client.createAlbum(name)
        let album = try #require(try await client.albums().first { $0.name == name })
        #expect(album.count == 0 && album.cover == nil)
        let photo = try await client.item(at: "Photos/Library.jpg")
        try await client.add(photo, to: album)
        try await client.add(photo, to: album)
        let inside = try await client.photos(in: album)
        #expect(inside.map(\.path) == ["Photos/Library.jpg"] && inside.first?.id == photo.id)
        #expect(try await client.albums().first { $0.name == name }?.cover == photo.fileID)
        try await client.renameAlbum(album, to: name + " 2")
        let renamed = try #require(try await client.albums().first { $0.name == name + " 2" })
        try await client.remove(photo, from: renamed)
        #expect(try await client.photos(in: renamed).isEmpty)
        try await client.deleteAlbum(renamed)
        #expect(try await client.item(at: "Photos/Library.jpg").id == photo.id)

        let places = Collected()
        try await client.placedPhotos(page: 5) { await places.add($0) }
        let dublin = try #require(await places.all.first { $0.item.path == "Photos/dublin.jpg" })
        #expect(abs(dublin.latitude - 53.3497) < 0.001 && abs(dublin.longitude + 6.2603) < 0.001)
    }

    @Test func readsInPieces() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var data = Data(capacity: 5_000_000)
        for n in 0..<UInt32(1_250_000) { withUnsafeBytes(of: n.littleEndian) { data.append(contentsOf: $0) } }
        try data.write(to: file)
        let path = "куски \(UUID().uuidString.prefix(6)).mkv"
        _ = try await client.upload(file, to: path)
        let reader = RangeReader(client: client, path: path, size: Int64(data.count))
        let source = data
        let good = await withCheckedContinuation { done in
            Thread.detachNewThread {
                var ok = true
                var buffer = [UInt8](repeating: 0, count: 100_000)
                // С начала, через границу кусков, назад и в самый конец.
                for offset in [0, 50_000, 2_097_100, 4_999_990, 10, 3_000_001] {
                    let count = reader.read(at: Int64(offset), into: &buffer, count: buffer.count) ?? -1
                    ok = ok && count > 0 && Data(buffer.prefix(count)) == source.subdata(in: offset..<offset + count)
                }
                ok = ok && reader.read(at: Int64(source.count), into: &buffer, count: 10) == 0
                reader.cancel()
                ok = ok && reader.read(at: 0, into: &buffer, count: 10) == nil
                done.resume(returning: ok)
            }
        }
        #expect(good)
        try await client.delete(path)
    }

    @Test func photoFoldersLargestCopies() async throws {
        let client = self.client, root = "проба-место-\(UUID().uuidString.prefix(6))"
        for name in ["Семья", "Семья/Лето", "Дача", "Игры"] { try await client.ensureFolder(root + "/" + name) }
        defer { Task { try? await client.delete(root) } }
        func put(_ data: Data, _ path: String, _ age: Double) async throws {
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try data.write(to: file)
            _ = try await client.upload(file, to: root + "/" + path, modified: Date(timeIntervalSince1970: 1_700_000_000 - age))
        }
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31 / 7) })
        var other = big; other[150_010] ^= 1
        try await put(big, "Семья/a.jpg", 4)
        try await put(big, "Дача/b.jpg", 1)
        try await put(other, "Семья/Лето/c.jpg", 2)
        try await put(Data([1]), "Игры/d.jpg", 3)
        let feed = MediaFeed(client: client, folders: ["Семья", "Семья/Лето", "Дача", "нет такой"].map { root + "/" + $0 })
        let first = try await feed.next(2), rest = try await feed.next(2)
        #expect((first + rest).map(\.name) == ["b.jpg", "c.jpg", "a.jpg"])
        #expect(first.count == 2)
        let sizes = try await client.largest(limit: 20).map(\.size)
        #expect(sizes.count > 1 && sizes == sizes.sorted(by: >))
        let mine = try await client.copies().filter { $0.files.contains { $0.path.hasPrefix(root) } }
        #expect(mine.count == 1 && mine.first?.files.map(\.name) == ["a.jpg", "b.jpg"] && mine.first?.extra == 300_000)
        let local = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try big.write(to: local)
        let same = try await client.item(at: root + "/Дача/b.jpg"), changed = try await client.item(at: root + "/Семья/Лето/c.jpg")
        let yes = try await client.isSame(local, as: same), no = try await client.isSame(local, as: changed)
        #expect(yes && !no)
    }

    @Test func dayMusicContacts() async throws {
        let root = "проба-день-\(UUID().uuidString.prefix(6))"
        try await client.ensureFolder(root)
        let calendar = Calendar.current, today = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: .now)!
        func put(_ name: String, _ date: Date) async throws {
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try Data(name.utf8).write(to: file)
            _ = try await client.upload(file, to: root + "/" + name, modified: date)
        }
        try await put("два года.jpg", calendar.date(byAdding: .year, value: -2, to: today)!)
        try await put("пять лет.mov", calendar.date(byAdding: .year, value: -5, to: today)!)
        try await put("сегодня.jpg", today)
        try await put("рядом.jpg", calendar.date(byAdding: .day, value: 2, to: calendar.date(byAdding: .year, value: -2, to: today)!)!)
        try await put("песня.mp3", today)
        #expect(try await client.onThisDay(in: root).map(\.name) == ["два года.jpg", "пять лет.mov"])
        let song = try await client.item(at: root + "/песня.mp3")
        #expect(try await client.item(withID: song.fileID).path == song.path)
        await #expect(throws: CloudError.notFound) { try await client.item(withID: "999999999") }
        #expect(try await client.music(page: 3).contains { $0.path == root + "/песня.mp3" })
        try await client.delete(root)

        try await client.ensureAddressBook("proba", title: "Проба & Ко")
        try await client.ensureAddressBook("proba", title: "Проба & Ко")
        for name in ["Анна", "Анна Новая"] {
            try await client.saveContact("BEGIN:VCARD\r\nVERSION:3.0\r\nN:;\(name);;;\r\nFN:\(name)\r\nTEL:+353123\r\nEND:VCARD\r\n", id: "AB/1:ABPerson", in: "proba")
        }
        let card = client.url("remote.php/dav/addressbooks/users/\(client.account.userID)/proba/AB-1-ABPerson.vcf")
        let saved = String(decoding: try await client.send(client.request("GET", card)), as: UTF8.self)
        #expect(saved.contains("FN:Анна Новая") && saved.contains("UID:AB-1-ABPerson"))
        try await client.send(client.request("DELETE", card.deletingLastPathComponent()))
    }
}

private actor Collected {
    var all: [PlacedPhoto] = []
    func add(_ new: [PlacedPhoto]) { all += new }
}
