import CloudCore
import Foundation
import Testing
@testable import CloudArchive

private func sample(_ name: String) -> URL { Bundle.module.url(forResource: "Samples", withExtension: nil)!.appendingPathComponent(name) }
private func files(_ name: String, _ password: String? = nil) async throws -> [String: String] {
    var result: [String: String] = [:]
    try await Archive.extract(sample(name), named: name, password: password) { entry, file in
        if let file { result[entry.path] = String(decoding: try Data(contentsOf: file), as: UTF8.self) }
    }
    return result
}

@Suite struct ArchiveTests {
    @Test func names() {
        #expect(Archive.stem("фото.tar.gz") == "фото")
        #expect(Archive.stem("a.b.zip") == "a.b")
        #expect(Archive.isArchive("A.RAR") && !Archive.isArchive("a.pdf"))
        #expect(Archive.safe("../x") == nil && Archive.safe("a\\b") == "a/b" && Archive.safe("/a/./b/") == "a/b")
    }

    @Test func readsKinds() async throws {
        #expect(try await files("windows.zip") == ["Папка/отчёт.txt": "Привет", "Папка/plain.txt": "plain"])
        #expect(try await files("Папка.tar.gz") == ["Папка/письмо.txt": "Привет\n", "Папка/Глубже/note.txt": "hi\n"])
        #expect(try await files("seven.7z") == ["Папка/письмо.txt": "Привет\n", "Папка/Глубже/note.txt": "hi\n"])
        #expect(try await files("письмо.txt.gz") == ["письмо.txt": "Привет\n"])
        for name in ["old.rar", "five.rar"] {
            let found = try await files(name)
            #expect(!found.isEmpty && found.values.allSatisfy { !$0.isEmpty }, "\(name): \(found.keys)")
        }
    }

    @Test func leavesNothingOutside() async throws {
        #expect(try await files("bad.zip") == ["abs.txt": "y", "ok/файл.txt": "ok"])
    }

    @Test func password() async throws {
        #expect(try Archive.entries(of: sample("locked.zip"), named: "locked.zip").contains { $0.isEncrypted })
        #expect(try await files("locked.zip", "secret")["Папка/письмо.txt"] == "Привет\n")
        await #expect(throws: ArchiveError.password) { try await files("locked.zip") }
        await #expect(throws: ArchiveError.password) { try await files("locked.zip", "wrong") }
    }

    @Test func rubbish() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("это не архив".utf8).write(to: file)
        #expect(throws: ArchiveError.unreadable) { try Archive.entries(of: file, named: "x.zip") }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["NC_URL"] != nil)) func server() async throws {
        let env = ProcessInfo.processInfo.environment
        let client = CloudClient(account: Account(server: URL(string: env["NC_URL"]!)!, loginName: env["NC_USER"]!, userID: env["NC_USER"]!, displayName: ""), password: env["NC_PASSWORD"]!, userAgent: "test")
        let root = "архив-" + UUID().uuidString
        try await client.createFolder(root)
        defer { Task { try? await client.delete(root) } }
        let out = try await client.unpack(sample("Папка.tar.gz"), named: "Папка.tar.gz", to: root)
        #expect(out == root + "/Папка")
        #expect(Set(try await client.list(out).children.map { $0.name }) == ["письмо.txt", "Глубже"])
        // Второй раз прежнее не трогаем.
        #expect(try await client.unpack(sample("Папка.tar.gz"), named: "Папка.tar.gz", to: root) == root + "/Папка (2)")
        #expect(try await client.unpack(sample("locked.zip"), named: "locked.zip", password: "secret", to: root) == root + "/locked")
        let items = try await client.list(root).children.filter { $0.name == "Папка" }
        let zip = try await client.pack(items, named: "Сжато.zip", to: root)
        let back = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try await client.download(zip, to: back)
        #expect(Set(try Archive.entries(of: back, named: "Сжато.zip").map { $0.path }) == ["Папка", "Папка/письмо.txt", "Папка/Глубже", "Папка/Глубже/note.txt"])
        // Русские имена поймут и другие программы.
        try? FileManager.default.copyItem(at: back, to: URL(fileURLWithPath: "/CloudCore/.build/check.zip"))
        let hidden = try await client.pack(items, named: "Без.zip", to: root, skipping: [out + "/Глубже"])
        try await client.download(hidden, to: back)
        #expect(!(try Archive.entries(of: back, named: "Без.zip").contains { $0.path.contains("Глубже") }))
    }
}
