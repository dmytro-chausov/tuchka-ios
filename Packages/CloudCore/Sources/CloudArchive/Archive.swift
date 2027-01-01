import CArchive
import CloudCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

public struct ArchiveEntry: Sendable, Identifiable, Hashable {
    /// Путь внутри архива, уже безопасный: без «..» и ведущего «/».
    public let path: String
    public let isFolder: Bool
    /// У сжатых потоков размер заранее неизвестен.
    public let size: Int64?
    public let modified: Date?
    public let isEncrypted: Bool
    public var id: String { path }
    public var name: String { RemotePath.name(path) }
}

public enum ArchiveError: LocalizedError, Equatable {
    case unreadable, password, encryptionUnsupported, phoneFull, empty

    public var errorDescription: String? {
        switch self {
        case .unreadable: "Архив не читается: он повреждён, не докачан или такого вида приложение не знает."
        case .password: "Пароль не подошёл."
        case .encryptionUnsupported: "Такой архив с паролем приложение открыть не может. С паролем открываются только архивы ZIP."
        case .phoneFull: "На iPhone не хватает места, чтобы распаковать файл."
        case .empty: "В архиве нет файлов."
        }
    }
}

public enum Archive {
    private static let single: Set<String> = ["gz", "bz2", "xz"]
    private static let known: Set<String> = ["zip", "cbz", "rar", "cbr", "7z", "tar", "tgz", "tbz", "tbz2", "txz"]

    private static func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }

    public static func isArchive(_ name: String) -> Bool { known.contains(ext(name)) || single.contains(ext(name)) }

    /// «фото.tar.gz» → «фото»
    public static func stem(_ name: String) -> String {
        guard isArchive(name) else { return name }
        let short = (name as NSString).deletingPathExtension
        return ext(short) == "tar" ? (short as NSString).deletingPathExtension : short
    }

    /// Один сжатый файл, а не набор: «журнал.txt.gz».
    private static func isSingle(_ name: String) -> Bool { single.contains(ext(name)) && ext((name as NSString).deletingPathExtension) != "tar" }

    public static func entries(of file: URL, named name: String, password: String? = nil) throws -> [ArchiveEntry] {
        let reader = try Reader(file, name: name, password: password)
        var result: [ArchiveEntry] = [], seen = Set<String>()
        while let entry = try reader.next() {
            try Task.checkCancellation()
            if seen.insert(entry.path).inserted { result.append(entry) }
        }
        return result
    }

    /// Распаковывает по одному файлу: следующий появляется на диске, когда `each` закончил с прежним и тот удалён.
    public static func extract(_ file: URL, named name: String, password: String? = nil, only: Set<String>? = nil,
                               each: (ArchiveEntry, URL?) async throws -> Void) async throws {
        let reader = try Reader(file, name: name, password: password)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var left = only
        while let entry = try reader.next() {
            try Task.checkCancellation()
            if let only, !only.contains(entry.path) { continue }
            if entry.isFolder { try await each(entry, nil) } else {
                let place = folder.appendingPathComponent(UUID().uuidString)
                try reader.write(to: place, expected: entry.size)
                try await each(entry, place)
                try? FileManager.default.removeItem(at: place)
            }
            left?.remove(entry.path)
            if left?.isEmpty == true { return }
        }
    }

    /// Имена без пометки о кодировке: либо UTF-8, либо русская Windows (CP866).
    static func decode(_ bytes: [UInt8]) -> String {
        if let text = String(validatingUTF8: bytes.map(CChar.init(bitPattern:)) + [0]) { return text.precomposedStringWithCanonicalMapping }
        var scalars = String.UnicodeScalarView()
        for byte in bytes {
            let code: UInt32 = switch byte {
            case 0..<0x80: UInt32(byte)
            case 0x80...0xAF: 0x410 + UInt32(byte) - 0x80
            case 0xE0...0xEF: 0x440 + UInt32(byte) - 0xE0
            case 0xF0: 0x401
            case 0xF1: 0x451
            case 0xF2: 0x404
            case 0xF3: 0x454
            case 0xF4: 0x407
            case 0xF5: 0x457
            case 0xFC: 0x2116
            default: 0x5F
            }
            scalars.append(Unicode.Scalar(code)!)
        }
        return String(scalars)
    }

    /// Архив мог прийти от чужих: путь не должен выйти за пределы папки.
    static func safe(_ path: String) -> String? {
        let parts = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init).filter { $0 != "." }
        guard !parts.isEmpty, parts.allSatisfy(RemotePath.isSafeName) else { return nil }
        // Служебные файлы Mac никому не нужны.
        if parts[0] == "__MACOSX" || parts.last == ".DS_Store" { return nil }
        return parts.joined(separator: "/")
    }

    /// Без UTF-8 библиотека теряет русские имена.
    static let prepare: Void = {
        for name in ["en_US.UTF-8", "C.UTF-8", "UTF-8"] where setlocale(LC_CTYPE, name) != nil { return }
    }()
}

private final class Reader {
    private let handle: OpaquePointer
    private let singleName: String?
    private let hasPassword: Bool

    init(_ file: URL, name: String, password: String?) throws {
        _ = Archive.prepare
        handle = archive_read_new()
        hasPassword = password != nil
        archive_read_support_filter_all(handle)
        archive_read_support_format_all(handle)
        let ext = (name as NSString).pathExtension.lowercased(), short = (name as NSString).deletingPathExtension
        let isSingle = ["gz", "bz2", "xz"].contains(ext) && (short as NSString).pathExtension.lowercased() != "tar"
        singleName = isSingle ? short : nil
        if isSingle { archive_read_support_format_raw(handle) }
        // Библиотека Apple склеивает файлы со служебными из __MACOSX и на чужих архивах сбивается. Нам они не нужны.
        archive_read_set_format_option(handle, "zip", "mac-ext", nil)
        if let password { archive_read_add_passphrase(handle, password) }
        guard archive_read_open_filename(handle, file.path, 256 * 1024) == 0 else {
            // Память освободит deinit: к этому месту объект уже собран целиком.
            throw failure()
        }
    }

    deinit { archive_read_free(handle) }

    private func failure() -> ArchiveError {
        let text = archive_error_string(handle).map { String(cString: $0).lowercased() } ?? ""
        if text.contains("passphrase") { return .password }
        if text.contains("encrypt") { return hasPassword && text.contains("incorrect") ? .password : .encryptionUnsupported }
        return .unreadable
    }

    func next() throws -> ArchiveEntry? {
        while true {
            var found: OpaquePointer?
            let code = archive_read_next_header(handle, &found)
            if code == 1 { return nil }
            // -20: предупреждение, например о непонятном имени; сама запись читается.
            guard code == 0 || code == -20, let found else { throw failure() }
            let type = UInt32(archive_entry_filetype(found)) & 0o170000
            // Ссылки и устройства пропускаем.
            guard type == 0o100000 || type == 0o040000 || type == 0 else { continue }
            let path: String?
            if let singleName { path = singleName }
            else if let raw = archive_entry_pathname(found) { path = Archive.safe(Archive.decode(Array(UnsafeBufferPointer(start: raw, count: strlen(raw))).map(UInt8.init(bitPattern:)))) }
            else { path = archive_entry_pathname_utf8(found).flatMap { Archive.safe(String(cString: $0).precomposedStringWithCanonicalMapping) } }
            guard let path else { continue }
            return ArchiveEntry(path: path, isFolder: type == 0o040000,
                                size: archive_entry_size_is_set(found) != 0 ? archive_entry_size(found) : nil,
                                modified: archive_entry_mtime_is_set(found) != 0 ? Date(timeIntervalSince1970: TimeInterval(archive_entry_mtime(found))) : nil,
                                isEncrypted: archive_entry_is_encrypted(found) != 0)
        }
    }

    func write(to file: URL, expected: Int64?) throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw ArchiveError.phoneFull }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        var buffer = [UInt8](repeating: 0, count: 256 * 1024), written: Int64 = 0, checked: Int64 = -1
        // Запас, чтобы iPhone не остался совсем без места: размер в архиве мог быть и неправдой.
        func room(_ need: Int64) throws {
            let free = (try? FileManager.default.attributesOfFileSystem(forPath: file.deletingLastPathComponent().path)[.systemFreeSize] as? NSNumber)?.int64Value
            if let free, free < need + 200_000_000 { throw ArchiveError.phoneFull }
        }
        try room(expected ?? 0)
        while true {
            try Task.checkCancellation()
            let count = archive_read_data(handle, &buffer, buffer.count)
            if count == 0 { return }
            guard count > 0 else { throw failure() }
            try output.write(contentsOf: Data(buffer[0..<count]))
            written += Int64(count)
            if written / 50_000_000 != checked { checked = written / 50_000_000; try room(0) }
        }
    }
}

/// Собирает ZIP.
public final class ZipWriter {
    private let handle: OpaquePointer
    private var closed = false
    /// Фото, видео и архивы уже сжаты, второй раз жать их долго и без толку.
    private static let packed: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "gif", "webp", "mp4", "mov", "m4v", "mkv", "avi", "webm", "mp3", "m4a", "aac", "flac", "ogg",
                                              "zip", "rar", "7z", "gz", "xz", "bz2", "docx", "xlsx", "pptx", "odt", "ods", "odp", "epub"]

    public init(_ file: URL) throws {
        _ = Archive.prepare
        handle = archive_write_new()
        archive_write_set_format_zip(handle)
        guard archive_write_open_filename(handle, file.path) == 0 else { throw ArchiveError.phoneFull }
    }

    deinit { archive_write_free(handle) }

    private func header(_ path: String, _ type: UInt32, _ mode: mode_t, size: Int64, _ modified: Date?) throws {
        let entry = archive_entry_new()!
        defer { archive_entry_free(entry) }
        archive_entry_set_pathname_utf8(entry, path)
        archive_entry_set_filetype(entry, type)
        archive_entry_set_perm(entry, mode)
        archive_entry_set_size(entry, size)
        archive_entry_set_mtime(entry, time_t((modified ?? Date()).timeIntervalSince1970), 0)
        guard archive_write_header(handle, entry) >= -20 else { throw ArchiveError.phoneFull }
    }

    public func addFolder(_ path: String, modified: Date?) throws {
        try header(path + "/", 0o040000, 0o755, size: 0, modified)
        archive_write_finish_entry(handle)
    }

    public func addFile(_ file: URL, as path: String, modified: Date?) throws {
        if Self.packed.contains((path as NSString).pathExtension.lowercased()) { archive_write_zip_set_compression_store(handle) }
        else { archive_write_zip_set_compression_deflate(handle) }
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        try header(path, 0o100000, 0o644, size: size, modified)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        while let data = try input.read(upToCount: 256 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            let written = data.withUnsafeBytes { archive_write_data(handle, $0.baseAddress, $0.count) }
            guard written == data.count else { throw ArchiveError.phoneFull }
        }
        guard archive_write_finish_entry(handle) >= -20 else { throw ArchiveError.phoneFull }
    }

    public func finish() throws {
        guard archive_write_close(handle) >= -20 else { throw ArchiveError.phoneFull }
    }
}
