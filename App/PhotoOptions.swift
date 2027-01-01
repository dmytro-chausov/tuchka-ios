import CloudCore
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Как называть и в каком виде отправлять снимки.
struct PhotoOptions: Codable, Equatable {
    /// Имя вида «26-12-31 15-20-14 5126.jpg» вместо «IMG_5126.jpg».
    var namesByDate = false
    var mask = Self.defaultMask
    var convertsToJPEG = false
    var livePhotos = true
    /// После загрузки iPhone спрашивает, удалить ли снимки.
    var deletesUploaded = false

    // Появились позже остальных: в сохранённых настройках их может не быть.
    var folder: String?
    var folders: Layout?
    var albums: [String]?

    enum Layout: String, Codable, CaseIterable, Identifiable {
        case months, years, flat
        var id: Self { self }
        var title: String { switch self { case .months: tr("По годам и месяцам"); case .years: tr("По годам"); case .flat: tr("Всё вместе") } }
    }

    var remoteFolder: String { folder ?? "Фото с iPhone" } // не переводится
    var layout: Layout {
        get { folders ?? .months }
        set { folders = newValue }
    }
    var albumIDs: [String] { albums ?? [] }

    /// Папка на сервере для снимка, сделанного в этот день.
    func destination(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
        let year = String(format: "%04d", parts.year ?? 1970), month = String(format: "%02d", parts.month ?? 1)
        switch layout {
        case .months: return RemotePath.join(remoteFolder, year + "/" + month)
        case .years: return RemotePath.join(remoteFolder, year)
        case .flat: return remoteFolder
        }
    }

    static let defaultMask = "yy-MM-dd HH-mm-ss"

    /// Имя без расширения. Последние цифры имени из камеры не дают двум снимкам одной секунды совпасть.
    func baseName(original: String, date: Date) -> String {
        guard namesByDate else { return original }
        let digits = String(original.filter(\.isNumber).suffix(4))
        let counter = String(repeating: "0", count: 4 - digits.count) + digits
        return Self.format(mask, date) + " " + counter
    }

    static func format(_ mask: String, _ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = mask.trimmingCharacters(in: .whitespaces).isEmpty ? defaultMask : mask
        return formatter.string(from: date).components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\n")).joined(separator: "-")
    }

    static func isHEIC(_ name: String) -> Bool { ["heic", "heif", "hif"].contains((name as NSString).pathExtension.lowercased()) }

    /// Дата, место съёмки и поворот остаются в файле.
    static func convertToJPEG(_ file: URL) throws {
        let output = file.appendingPathExtension("jpg")
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let target = CGImageDestinationCreateWithURL(output as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { throw CocoaError(.fileReadCorruptFile) }
        CGImageDestinationAddImageFromSource(target, source, CGImageSourceGetPrimaryImageIndex(source), [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(target) else {
            try? FileManager.default.removeItem(at: output)
            throw CocoaError(.fileWriteUnknown)
        }
        _ = try FileManager.default.replaceItemAt(file, withItemAt: output)
    }
}
