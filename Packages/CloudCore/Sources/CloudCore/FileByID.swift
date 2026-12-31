extension CloudClient {
    /// Находит файл по его номеру на сервере: он не меняется при переносе и переименовании.
    public func item(withID id: String) async throws -> RemoteItem {
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else { throw CloudError.notFound }
        let found = try await search(where: "<d:eq><d:prop><oc:fileid/></d:prop><d:literal>\(id)</d:literal></d:eq>", select: Self.properties, offset: 0, limit: 1)
        guard let item = found.first else { throw CloudError.notFound }
        return item
    }
}
