import Foundation

/// Передачи, которые iOS заканчивает сама, даже когда приложение закрыто.
@MainActor
final class BackgroundUploads: NSObject {
    static let shared = BackgroundUploads()
    nonisolated static let identifier = "app.nextcloudsync.ios.uploads"
    /// Временные копии снимков: система читает их, пока идёт передача.
    nonisolated static let folder = URL.cachesDirectory.appending(path: "outgoing")

    /// Снимок и удалось ли отправить один из его файлов.
    var finished: (String, Bool) -> Void = { _, _ in }
    private var session: URLSession!

    override private init() {
        super.init()
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForResource = 24 * 3600
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func send(_ request: URLRequest, file: URL, asset: String, wifiOnly: Bool) {
        var request = request
        request.allowsExpensiveNetworkAccess = !wifiOnly
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = asset + "\n" + file.lastPathComponent
        task.resume()
    }

    func pendingAssets() async -> Set<String> {
        let tasks = await session.allTasks
        let names = Set(tasks.compactMap { $0.taskDescription?.components(separatedBy: "\n").last })
        // Копии, которые больше никто не отправляет.
        let old = Date(timeIntervalSinceNow: -3600)
        for url in (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        where !names.contains(url.lastPathComponent) {
            if let date = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate, date < old { try? FileManager.default.removeItem(at: url) }
        }
        return Set(tasks.compactMap { $0.taskDescription?.components(separatedBy: "\n").first })
    }

    func cancelAll() { session.getAllTasks { $0.forEach { $0.cancel() } } }
}

extension BackgroundUploads: URLSessionTaskDelegate {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let parts = task.taskDescription?.components(separatedBy: "\n"), parts.count == 2 else { return }
        try? FileManager.default.removeItem(at: Self.folder.appending(path: parts[1]))
        // 412: такое имя уже занято. Разберётся обычная отправка, она сравнит размер и при нужде даст номер.
        let ok = error == nil && (200..<300).contains((task.response as? HTTPURLResponse)?.statusCode ?? 0)
        Task { @MainActor in self.finished(parts[0], ok) }
    }
}
