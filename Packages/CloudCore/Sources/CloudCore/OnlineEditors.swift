import Foundation

/// Ответ сервера о подключённых редакторах документов.
public struct OnlineEditors: Decodable, Sendable, Equatable {
    public struct Editor: Decodable, Sendable, Equatable, Identifiable {
        public let id: String
        public let name: String
        public let mimetypes: [String]
        public let optionalMimetypes: [String]
    }

    public struct Creator: Decodable, Sendable, Equatable, Identifiable {
        public let id: String
        public let editor: String
        public let name: String
        public let `extension`: String
    }

    public let editors: [Editor]
    public let creators: [Creator]

    public init(editors: [Editor] = [], creators: [Creator] = []) {
        self.editors = editors
        self.creators = creators
    }

    private enum Keys: String, CodingKey { case editors, creators }

    public init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: Keys.self)
        // PHP отдаёт пустой словарь как пустой массив.
        editors = ((try? box.decode([String: Editor].self, forKey: .editors)) ?? [:]).values.sorted { $0.id < $1.id }
        creators = ((try? box.decode([String: Creator].self, forKey: .creators)) ?? [:]).values.sorted { $0.id < $1.id }
    }

    public func editor(for contentType: String) -> Editor? {
        editors.first { $0.mimetypes.contains(contentType) } ?? editors.first { $0.optionalMimetypes.contains(contentType) }
    }
}
