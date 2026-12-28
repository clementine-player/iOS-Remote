import Foundation
import Synchronization

/// Clementine's answers to REQUEST_SYNC_MANIFEST, handed to whoever asked for each source.
@MainActor
public final class SyncManifests {
    private var waiting: [UUID: (sourceID: String, continuation: CheckedContinuation<Pb_Remote_ResponseSyncManifest, any Error>)] = [:]

    public init() {}

    /// Hands on a SYNC_MANIFEST from Clementine.
    public func handle(_ message: RemoteMessage) {
        guard message.type == .syncManifest else { return }
        let manifest = message.responseSyncManifest
        for (id, waiter) in waiting where waiter.sourceID == manifest.sourceID {
            waiting[id] = nil
            waiter.continuation.resume(returning: manifest)
        }
    }

    /// Fails every pending manifest request, such as when the session drops or suspends.
    public func failAll(_ error: any Error = SyncConnectionError.notConnected) {
        let pending = waiting
        waiting.removeAll()
        for waiter in pending.values {
            waiter.continuation.resume(throwing: error)
        }
    }

    /// Sends [request] with [send], and waits for Clementine's answer for the same source: at
    /// most [timeout], after which it throws.
    func ask(
        _ request: Pb_Remote_RequestSyncManifest,
        isConnected: @MainActor () -> Bool = { true },
        send: @MainActor (RemoteMessage) -> Void,
        timeout: Duration
    ) async throws -> Pb_Remote_ResponseSyncManifest {
        try Task.checkCancellation()
        guard isConnected() else {
            throw SyncConnectionError.notConnected
        }
        let id = UUID()
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            self?.fail(id, SyncConnectionError.noAnswer(request.sourceID))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // If cancelled before storing, onCancel's @MainActor Task won't find waiting[id];
                // resume right away instead of inserting a leaked continuation.
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                // Re-check synchronously on @MainActor alongside waiting[id] insertion so a
                // disconnect between hops cannot miss failAll() and stall until timeout.
                guard isConnected() else {
                    continuation.resume(throwing: SyncConnectionError.notConnected)
                    return
                }
                // Listening before asking, so the answer can't come first.
                waiting[id] = (request.sourceID, continuation)
                send(RemoteMessage(.requestSyncManifest) { $0.requestSyncManifest = request })
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.fail(id, CancellationError())
            }
        }
    }

    private func fail(_ id: UUID, _ error: any Error) {
        waiting.removeValue(forKey: id)?.continuation.resume(throwing: error)
    }
}

public enum SyncConnectionError: Error, Equatable, LocalizedError {
    /// Clementine didn't answer for this source in time.
    case noAnswer(String)
    /// Not connected to Clementine, so there's nowhere to fetch songs from.
    case notConnected
    /// Clementine's 206 Partial Content response had a Content-Range at an unexpected offset.
    case rangeMismatch
    /// Clementine's HTTP server answered with this status.
    case status(Int)
    /// The manifest pointed somewhere other than the computer Clementine is on.
    case notOnServer(String)
    /// The connection is encrypted, but this phone no longer has the pairing that needs.
    case notPaired
    /// The encrypted connection to fetch a song over couldn't be made.
    case encryptionFailed
    /// The connection a song was coming over couldn't be made, or ended early.
    case connectionLost
    /// What answered didn't make sense as HTTP.
    case badAnswer

    public var errorDescription: String? {
        switch self {
        case .noAnswer(let sourceID): "Clementine didn't answer for \(sourceID)"
        case .notConnected: "Not connected"
        case .rangeMismatch: "Clementine sent an unexpected Content-Range"
        case .status(let code): "Clementine answered \(code)"
        case .notOnServer(let url): "Not a download from the connected Clementine: \(url)"
        case .notPaired: "Not paired with this Clementine"
        case .encryptionFailed: "Couldn't make an encrypted connection to Clementine"
        case .connectionLost: "The connection to Clementine was lost"
        case .badAnswer: "Clementine sent an unexpected answer"
        }
    }
}

private final class DownloadTransfer: @unchecked Sendable {
    private enum ContinuationState {
        case pending
        case waiting(CheckedContinuation<Int, any Error>)
        case completed(Result<Int, any Error>)
        case finished
    }

    let destination: URL
    let etagURL: URL
    let expectedOffset: Int64
    var file: FileHandle?
    var statusCode = 0
    var receivedBytes = 0
    var writeError: (any Error)?
    private let continuationState = Mutex<ContinuationState>(.pending)
    private let cancelled = Mutex(false)

    var isCancelled: Bool {
        cancelled.withLock { $0 }
    }

    func markCancelled() {
        cancelled.withLock { $0 = true }
    }

    func store(_ continuation: CheckedContinuation<Int, any Error>) -> Bool {
        let immediate = continuationState.withLock { state -> Result<Int, any Error>? in
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .completed(let result):
                state = .finished
                return result
            case .waiting, .finished:
                state = .finished
                return .failure(CancellationError())
            }
        }
        if let immediate {
            continuation.resume(with: immediate)
            return false
        }
        return true
    }

    func finish(with result: Result<Int, any Error>) {
        let continuation = continuationState.withLock { state -> CheckedContinuation<Int, any Error>? in
            switch state {
            case .pending:
                state = .completed(result)
                return nil
            case .waiting(let continuation):
                state = .finished
                return continuation
            case .completed, .finished:
                return nil
            }
        }
        continuation?.resume(with: result)
    }

    init(destination: URL, etagURL: URL, expectedOffset: Int64) {
        self.destination = destination
        self.etagURL = etagURL
        self.expectedOffset = expectedOffset
    }

    /// Takes the start of Clementine's answer, and opens the file for what follows: to carry on
    /// with it, or from the start. Throws if the answer isn't the song.
    func begin(status: Int, header: (String) -> String?) throws {
        statusCode = status
        let etag = header("ETag")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if status == 206, expectedOffset > 0 {
            // Verify Content-Range starts at expectedOffset before appending; a mismatched 206
            // (or an unexpected 206 when no Range was sent) must fail instead of corrupting.
            let contentRange = header("Content-Range")?.lowercased() ?? ""
            guard contentRange.hasPrefix("bytes \(expectedOffset)-") else {
                throw SyncConnectionError.rangeMismatch
            }
            let handle = try FileHandle(forWritingTo: destination)
            try handle.seekToEnd()
            file = handle
        } else if status == 200 {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            file = try FileHandle(forWritingTo: destination)
        } else {
            throw SyncConnectionError.status(status)
        }
        Self.saveETag(etag, to: etagURL)
    }

    func write(_ data: Data) throws {
        try file?.write(contentsOf: data)
        receivedBytes += data.count
    }

    func close() {
        try? file?.close()
        file = nil
    }

    private static func saveETag(_ etag: String, to url: URL) {
        if etag.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else {
            try? Data(etag.utf8).write(to: url, options: .atomic)
        }
    }
}

private final class DownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let transfers = Mutex<[Int: DownloadTransfer]>([:])

    func register(_ transfer: DownloadTransfer, for taskIdentifier: Int) {
        transfers.withLock { $0[taskIdentifier] = transfer }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let transfer = transfers.withLock({ $0[dataTask.taskIdentifier] }) else {
            completionHandler(.cancel)
            return
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        do {
            try transfer.begin(status: status) { http?.value(forHTTPHeaderField: $0) }
            completionHandler(.allow)
        } catch {
            transfer.writeError = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfers.withLock({ $0[dataTask.taskIdentifier] }) else { return }
        do {
            try transfer.write(data)
        } catch {
            transfer.writeError = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let transfer = transfers.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else { return }
        transfer.close()
        if transfer.receivedBytes > 0 {
            Traffic.add(received: transfer.receivedBytes)
        }
        if let writeError = transfer.writeError {
            transfer.finish(with: .failure(writeError))
        } else if transfer.statusCode != 0, transfer.statusCode != 200, transfer.statusCode != 206 {
            transfer.finish(with: .failure(SyncConnectionError.status(transfer.statusCode)))
        } else if let error {
            // Distinguish user/task cancellation from delegate-triggered dataTask.cancel()
            // (e.g. writeError or bad HTTP status) so real sync errors surface accurately.
            if transfer.isCancelled, (error as? URLError)?.code == .cancelled {
                transfer.finish(with: .failure(CancellationError()))
            } else {
                transfer.finish(with: .failure(error))
            }
        } else {
            transfer.finish(with: .success(transfer.statusCode))
        }
    }

    // A redirect could send the download anywhere, so only Clementine's own answer counts: the
    // redirect itself completes the task, and its status fails the download.
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// URLSession retains its delegate strongly until invalidated; wrapping it in SessionBox ensures
// invalidateAndCancel() runs when the connection finishes or deallocates.
private final class SessionBox: Sendable {
    let session: URLSession
    let delegate: DownloadDelegate

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let delegate = DownloadDelegate()
        self.delegate = delegate
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    deinit {
        session.invalidateAndCancel()
    }
}

/// The connected Clementine, for [SyncEngine]: manifests are asked for over the session's
/// connection ([send], answered through [manifests]), and songs are fetched from its HTTP server,
/// on the same address and port ([server]), as the renderer does. When that connection is encrypted
/// ([isEncrypted]), songs are fetched inside TLS too, with [psk]: Clementine refuses them in the
/// clear.
public struct ClementineSyncConnection: SyncConnection {
    /// Resolving a big artist or playlist takes Clementine a moment.
    public static let manifestTimeout = Duration.seconds(60)

    public let serverID: String
    private let manifests: SyncManifests
    private let send: @MainActor @Sendable (RemoteMessage) -> Void
    private let server: @MainActor @Sendable () -> Endpoint?
    private let isConnected: @MainActor @Sendable () -> Bool
    private let isEncrypted: @MainActor @Sendable () -> Bool
    private let psk: @Sendable () -> Psk?
    private let timeout: Duration
    private let box = SessionBox()

    public init(
        serverID: String, manifests: SyncManifests, send: @escaping @MainActor @Sendable (RemoteMessage) -> Void,
        server: @escaping @MainActor @Sendable () -> Endpoint?,
        isConnected: @escaping @MainActor @Sendable () -> Bool = { true },
        isEncrypted: @escaping @MainActor @Sendable () -> Bool = { false },
        psk: @escaping @Sendable () -> Psk? = { nil },
        timeout: Duration = Self.manifestTimeout
    ) {
        self.serverID = serverID
        self.manifests = manifests
        self.send = send
        self.server = server
        self.isConnected = isConnected
        self.isEncrypted = isEncrypted
        self.psk = psk
        self.timeout = timeout
    }

    public func invalidate() {
        box.invalidate()
    }

    public func manifest(_ request: Pb_Remote_RequestSyncManifest) async throws -> Pb_Remote_ResponseSyncManifest {
        try await manifests.ask(request, isConnected: isConnected, send: send, timeout: timeout)
    }

    /// Where to fetch [path] from: the computer Clementine is on, or nowhere. Sync only ever
    /// downloads from the Clementine it's connected to, so an absolute URL counts only when it is
    /// http on that same host. Another port there reaches nothing the connection itself couldn't,
    /// so it's allowed. Another host, another scheme or a user name is refused rather than fetched.
    @MainActor
    static func resolveOnServer(_ path: String, on server: Endpoint?) -> URL? {
        guard let url = Renderer.resolve(path, on: server),
              let base = Renderer.resolve("/", on: server),
              url.scheme?.lowercased() == "http",
              url.user == nil, url.password == nil,
              let host = url.host(percentEncoded: false)?.lowercased(),
              host == base.host(percentEncoded: false)?.lowercased()
        else { return nil }
        return url
    }

    public func download(_ path: String, to file: URL) async throws {
        let server = server
        let isEncrypted = isEncrypted
        let resolved = await MainActor.run { () -> (endpoint: Endpoint?, encrypted: Bool, url: URL?) in
            let endpoint = server()
            return (endpoint, isEncrypted(), Self.resolveOnServer(path, on: endpoint))
        }
        guard let endpoint = resolved.endpoint else { throw SyncConnectionError.notConnected }
        guard let url = resolved.url else { throw SyncConnectionError.notOnServer(path) }
        let encryptedHost = resolved.encrypted ? endpoint.host : nil
        let etagURL = file.appendingPathExtension("etag")
        do {
            try await downloadOnce(url: url, encryptedHost: encryptedHost, to: file, etagURL: etagURL, allowResume: true)
            try? FileManager.default.removeItem(at: etagURL)
        } catch SyncConnectionError.status(416), SyncConnectionError.rangeMismatch {
            // Partial offset or ETag is stale; discard the partial file and retry from byte 0.
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: etagURL)
            try await downloadOnce(url: url, encryptedHost: encryptedHost, to: file, etagURL: etagURL, allowResume: false)
            try? FileManager.default.removeItem(at: etagURL)
        }
    }

    /// Fetches `url` once: inside TLS from `encryptedHost`, if there is one, and in the clear
    /// otherwise.
    private func downloadOnce(
        url: URL, encryptedHost: String?, to file: URL, etagURL: URL, allowResume: Bool
    ) async throws {
        try Task.checkCancellation()
        var headers: [(name: String, value: String)] = []
        var offset: Int64 = 0
        // Only send Range when a matching non-empty ETag was saved so resumed bytes are
        // guaranteed to belong to the same version of the track.
        if allowResume,
           let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value,
           size > 0,
           let etagData = try? Data(contentsOf: etagURL),
           let etag = String(data: etagData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !etag.isEmpty {
            offset = size
            headers = [("Range", "bytes=\(offset)-"), ("If-Range", etag)]
        }

        let transfer = DownloadTransfer(destination: file, etagURL: etagURL, expectedOffset: offset)
        if let encryptedHost {
            // Never in the clear instead: a paired Clementine isn't talked to that way.
            guard let psk = psk() else { throw SyncConnectionError.notPaired }
            defer { transfer.close() }
            try await EncryptedHTTP.get(
                url, host: encryptedHost, psk: psk, headers: headers,
                onAnswer: { answer in try transfer.begin(status: answer.status, header: answer.header) },
                onBody: transfer.write)
            return
        }

        var request = URLRequest(url: url)
        for header in headers {
            request.setValue(header.value, forHTTPHeaderField: header.name)
        }
        let task = box.session.dataTask(with: request)
        box.delegate.register(transfer, for: task.taskIdentifier)
        _ = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, any Error>) in
                if transfer.store(continuation) {
                    if Task.isCancelled {
                        transfer.markCancelled()
                        task.cancel()
                    }
                    task.resume()
                }
            }
        } onCancel: {
            transfer.markCancelled()
            task.cancel()
        }
    }
}
