import Foundation

/// Русский текст в коде служит ключом, переводы лежат в Localizable.strings. Полноту проверяет tools/words.py.
func tr(_ phrase: Phrase) -> String { Words.fill(Words.find(phrase.key), phrase.values) }

/// Для текстов, которые заранее неизвестны: названия разделов из перечислений, ошибки пакета.
func tr(key: String) -> String { Words.find(key) }

struct Phrase: ExpressibleByStringInterpolation {
    fileprivate var key = "", values: [String] = []

    init(stringLiteral value: String) { key = value }
    init(stringInterpolation parts: Parts) { key = parts.key; values = parts.values }

    struct Parts: StringInterpolationProtocol {
        fileprivate var key = "", values: [String] = []
        init(literalCapacity: Int, interpolationCount: Int) {}
        mutating func appendLiteral(_ literal: String) { key += literal }
        mutating func appendInterpolation(_ value: some Any) { key += "%@"; values.append("\(value)") }
    }
}

enum Words {
    /// Выбор хранится там же, куда его пишут настройки iPhone, поэтому системные окна и даты берут тот же язык.
    private static let key = "AppleLanguages"

    /// Язык, выбранный для приложения; nil — как в iPhone.
    static var chosen: String? {
        let own = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }?[key] as? [String]
        return own?.first.map { String($0.prefix(2)) }
    }

    static func choose(_ language: String?) {
        if let language { UserDefaults.standard.set([language], forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        let wanted = UserDefaults.standard.stringArray(forKey: key) ?? []
        current = language ?? Bundle.preferredLocalizations(from: Bundle.main.localizations, forPreferences: wanted).first ?? "en"
    }

    /// Расширения узнают выбранный язык от приложения.
    private(set) static var current: String = {
        let own = Bundle.main.preferredLocalizations.first ?? "en"
        return Bundle.main.bundleURL.pathExtension == "appex" ? SharedLogin.read()?.language ?? own : own
    }() { didSet { table = load() } }

    static var locale: Locale { Locale(identifier: current) }

    private static var table = load()

    private static func load() -> Bundle {
        Bundle.main.path(forResource: current, ofType: "lproj").flatMap(Bundle.init(path:)) ?? .main
    }

    fileprivate static func find(_ key: String) -> String { table.localizedString(forKey: key, value: key, table: nil) }

    /// Ставит значения на места %@; %1$@ и %2$@ нужны там, где в переводе другой порядок слов.
    fileprivate static func fill(_ text: String, _ values: [String]) -> String {
        guard !values.isEmpty else { return text }
        var result = "", rest = Substring(text), next = 0
        while let sign = rest.firstIndex(of: "%") {
            result += rest[..<sign]
            rest = rest[sign...]
            if rest.hasPrefix("%@") {
                if next < values.count { result += values[next] }
                next += 1
                rest = rest.dropFirst(2)
            } else if let number = rest.dropFirst().first?.wholeNumberValue, rest.dropFirst(2).hasPrefix("$@"), values.indices.contains(number - 1) {
                result += values[number - 1]
                rest = rest.dropFirst(4)
            } else {
                result.append("%")
                rest = rest.dropFirst()
            }
        }
        return result + rest
    }
}
