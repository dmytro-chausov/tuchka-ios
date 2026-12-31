import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
import Security
#endif

public typealias ProgressHandler = @Sendable (Double) -> Void

/// Тонкая обёртка над URLSession: перенаправления, самоподписанные сертификаты, прогресс.
final class Transport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let followsRedirects: Bool
    private let trustedCertificate: Data?
    private let lock = NSLock()
    private var rejectedCertificate: Data?
    private var session: URLSession!

    init(followsRedirects: Bool, trustedCertificate: Data?) {
        self.followsRedirects = followsRedirects
        self.trustedCertificate = trustedCertificate
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 6
        #if !canImport(FoundationNetworking)
        config.waitsForConnectivity = false
        #endif
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func invalidate() { session.finishTasksAndInvalidate() }

    func data(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await wrap { let (data, response) = try await self.session.data(for: request); return (data, try Self.http(response)) }
    }

    func upload(_ request: URLRequest, file: URL, progress: ProgressHandler?) async throws -> (Data, HTTPURLResponse) {
        try await wrap {
            #if canImport(FoundationNetworking)
            let (data, response) = try await self.session.upload(for: request, fromFile: file)
            #else
            let (data, response) = try await self.session.upload(for: request, fromFile: file, delegate: progress.map(ProgressDelegate.init))
            #endif
            return (data, try Self.http(response))
        }
    }

    func download(_ request: URLRequest, progress: ProgressHandler?) async throws -> (URL, HTTPURLResponse) {
        try await wrap {
            #if canImport(FoundationNetworking)
            let (url, response) = try await self.session.download(for: request)
            #else
            let (url, response) = try await self.session.download(for: request, delegate: progress.map(ProgressDelegate.init))
            #endif
            return (url, try Self.http(response))
        }
    }

    private static func http(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw CloudError.badResponse }
        return http
    }

    private func wrap<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch {
            if Task.isCancelled { throw CancellationError() }
            let rejected = lock.withLock { let r = rejectedCertificate; rejectedCertificate = nil; return r }
            if let rejected { throw CloudError.untrustedCertificate(sha256: rejected) }
            throw error
        }
    }

    // Пароль не должен уйти на чужой адрес, поэтому запросы с паролем перенаправлениям не следуют.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(followsRedirects ? request : nil)
    }

    #if canImport(CryptoKit)
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return completionHandler(.performDefaultHandling, nil)
        }
        if SecTrustEvaluateWithError(trust, nil) { return completionHandler(.performDefaultHandling, nil) }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        let digest = Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
        if digest == trustedCertificate {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            lock.withLock { rejectedCertificate = digest }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
    #endif
}

#if !canImport(FoundationNetworking)
private final class ProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let handler: ProgressHandler
    private var observation: NSKeyValueObservation?

    init(_ handler: @escaping ProgressHandler) { self.handler = handler }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [handler] progress, _ in handler(progress.fractionCompleted) }
    }
}
#endif
