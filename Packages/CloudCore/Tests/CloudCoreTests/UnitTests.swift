import Foundation
import Testing
@testable import CloudCore

private func file(_ etag: String, path: String = "a.txt") -> RemoteItem { RemoteItem(path: path, isFolder: false, etag: etag, size: 1) }
private let same = LocalEntry(isFolder: false, size: 1, modified: 10)
private let edited = LocalEntry(isFolder: false, size: 2, modified: 20)
private let base = SyncState(entries: ["a.txt": .init(isFolder: false, etag: "1", size: 1, localModified: 10)])

@Suite struct PlannerTests {
    func plan(_ l: LocalEntry?, _ r: RemoteItem?, _ b: SyncState = base) -> [SyncAction] {
        SyncPlanner.plan(local: l.map { ["a.txt": $0] } ?? [:], remote: r.map { ["a.txt": $0] } ?? [:], base: b)
    }

    @Test func threeWayTable() {
        #expect(plan(same, file("1")).isEmpty)
        #expect(plan(edited, file("1")) == [.upload("a.txt", replacing: "1")])
        #expect(plan(same, file("2")) == [.download("a.txt")])
        #expect(plan(edited, file("2")) == [.resolveConflict("a.txt")])
        #expect(plan(nil, file("1")) == [.deleteRemote("a.txt", isFolder: false, etag: "1")])
        #expect(plan(nil, file("2")) == [.download("a.txt")])
        #expect(plan(same, nil) == [.deleteLocal("a.txt", isFolder: false)])
        #expect(plan(edited, nil) == [.upload("a.txt", replacing: nil)])
        #expect(plan(nil, nil) == [.forget("a.txt")])
        #expect(plan(same, file("1"), SyncState()) == [.resolveConflict("a.txt")])
    }

    @Test func folderWithNewFileInsideIsRestored() {
        let base = SyncState(entries: ["d": .init(isFolder: true, etag: "x"), "d/old": .init(isFolder: false, etag: "1", size: 1, localModified: 10)])
        // На сервере папку удалили, а на телефоне в ней появился новый файл.
        let actions = SyncPlanner.plan(local: ["d": .init(isFolder: true), "d/old": same, "d/new": edited], remote: [:], base: base)
        #expect(actions == [.createRemoteFolder("d"), .upload("d/new", replacing: nil), .deleteLocal("d/old", isFolder: false)])
    }

    @Test func fileVersusFolderKeepsBoth() {
        let actions = SyncPlanner.plan(local: ["a.txt": same], remote: ["a.txt": RemoteItem(path: "a.txt", isFolder: true), "a.txt/x": file("1", path: "a.txt/x")], base: base)
        #expect(actions == [.setLocalAside("a.txt")])
    }

    @Test func massDeletionIsNoticed() {
        let entries = Dictionary(uniqueKeysWithValues: (0..<10).map { ("\($0)", SyncState.Entry(isFolder: false, etag: "1", size: 1, localModified: 10)) })
        let remote = Dictionary(uniqueKeysWithValues: entries.keys.map { ($0, file("1", path: $0)) })
        let state = SyncState(entries: entries)
        #expect(SyncPlanner.suspiciousDeletions(SyncPlanner.plan(local: [:], remote: remote, base: state), base: state)?.remote == 10)
    }
}

@Suite struct ParsingTests {
    @Test func hostileNamesAreRejected() {
        let root = "/remote.php/dav/files/u"
        #expect(MultiStatusParser.relativePath(href: "/remote.php/dav/files/u/%2E%2E/x", rootPath: root) == nil)
        #expect(MultiStatusParser.relativePath(href: "/remote.php/dav/files/u/a%2Fb", rootPath: root) == nil)
        #expect(MultiStatusParser.relativePath(href: "/remote.php/dav/files/u/%D0%B0%20b/c", rootPath: root) == "а b/c")
        #expect(MultiStatusParser.relativePath(href: "/other/x", rootPath: root) == nil)
    }

    @Test func truncatedListingIsAnError() {
        let xml = #"<d:multistatus xmlns:d="DAV:"><d:response><d:href>/f/u/a</d:href></d:response>"#
        #expect(throws: CloudError.self) { try MultiStatusParser.parse(Data(xml.utf8), rootPath: "/f/u") }
    }

    @Test(arguments: [("cloud.example.com", "https://cloud.example.com"), (" https://a.b/nextcloud/index.php/apps/files ", "https://a.b/nextcloud"),
                      ("http://10.0.0.5:8080/", "http://10.0.0.5:8080")])
    func addresses(_ typed: String, _ expected: String) throws { #expect(try LoginFlow.normalize(address: typed).absoluteString == expected) }

    @Test func proxyAddressIsRebased() throws {
        let url = LoginFlow.rebase(URL(string: "http://internal/login/v2/poll")!, onto: URL(string: "https://cloud.example.com:8443")!)
        #expect(url?.absoluteString == "https://cloud.example.com:8443/login/v2/poll")
    }

    @Test func etags() {
        #expect(ETag.normalize("W/\"abc-gzip\"") == "abc")
        #expect(RemotePath.adding(suffix: "2", to: "a.tar.gz") == "a.tar (2).gz")
        #expect(RemotePath.adding(suffix: "2", to: ".env") == ".env (2)")
    }
}
