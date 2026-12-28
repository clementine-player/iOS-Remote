import Foundation
import Network
import Synchronization
import Testing
@testable import ClementineKit

/// Fetching songs inside TLS from a paired Clementine, which refuses them in the clear.
@MainActor
struct EncryptedHTTPTests {
    static let key = Psk(identity: "d1:test", key: Data((0..<32).map { UInt8($0) }))

    static func connection(
        to server: FakeEncryptedHTTPServer, psk: Psk? = key
    ) -> ClementineSyncConnection {
        ClementineSyncConnection(
            serverID: "s", manifests: SyncManifests(), send: { _ in },
            server: { server.endpoint }, isEncrypted: { true }, psk: { psk })
    }

    static func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(path: "song.part")
    }

    @Test func fetchesASongInsideTLS() async throws {
        // More than a TLS record, or one read from the network, holds.
        let song = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let server = try await FakeEncryptedHTTPServer(psk: Self.key) { _ in
            .init("HTTP/1.1 200 OK\r\nContent-Length: \(song.count)\r\nETag: \"v1\"\r\n\r\n", body: song)
        }
        defer { server.stop() }
        let connection = Self.connection(to: server)
        defer { connection.invalidate() }
        let file = Self.temporaryFile()

        try await connection.download("/d/token/1", to: file)
        #expect(try Data(contentsOf: file) == song)
        #expect(!FileManager.default.fileExists(atPath: file.appendingPathExtension("etag").path))
        #expect(server.requests.count == 1)
        #expect(server.requests.first?.hasPrefix("GET /d/token/1 HTTP/1.1\r\n") == true)
        #expect(server.requests.first?.contains("\r\nRange:") == false)
    }

    @Test func carriesOnWithASongCutShort() async throws {
        let server = try await FakeEncryptedHTTPServer(psk: Self.key) { request in
            if request.contains("\r\nRange: bytes=4-\r\n"), request.contains("\r\nIf-Range: \"v1\"\r\n") {
                return .init(
                    "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 4-9/10\r\nContent-Length: 6\r\nETag: \"v1\"\r\n\r\n",
                    body: Data("456789".utf8))
            }
            // Closes six bytes too soon.
            return .init("HTTP/1.1 200 OK\r\nContent-Length: 10\r\nETag: \"v1\"\r\n\r\n", body: Data("0123".utf8))
        }
        defer { server.stop() }
        let connection = Self.connection(to: server)
        defer { connection.invalidate() }
        let file = Self.temporaryFile()

        await #expect(throws: SyncConnectionError.connectionLost) {
            try await connection.download("/d/token/1", to: file)
        }
        #expect(try Data(contentsOf: file) == Data("0123".utf8))

        try await connection.download("/d/token/1", to: file)
        #expect(try Data(contentsOf: file) == Data("0123456789".utf8))
    }

    @Test func startsAgainWhenItCantCarryOn() async throws {
        let server = try await FakeEncryptedHTTPServer(psk: Self.key) { request in
            if request.contains("\r\nRange:") {
                return .init("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\n\r\n")
            }
            return .init("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n", body: Data("song".utf8))
        }
        defer { server.stop() }
        let connection = Self.connection(to: server)
        defer { connection.invalidate() }
        let file = Self.temporaryFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("longer than the song".utf8).write(to: file)
        try Data("\"v1\"".utf8).write(to: file.appendingPathExtension("etag"))

        try await connection.download("/d/token/1", to: file)
        #expect(try Data(contentsOf: file) == Data("song".utf8))
        #expect(server.requests.count == 2)
    }

    @Test(arguments: [302, 403, 404])
    func anyOtherAnswerFails(status: Int) async throws {
        let server = try await FakeEncryptedHTTPServer(psk: Self.key) { _ in
            .init("HTTP/1.1 \(status) Status\r\nLocation: /elsewhere\r\nContent-Length: 0\r\n\r\n")
        }
        defer { server.stop() }
        let connection = Self.connection(to: server)
        defer { connection.invalidate() }
        let file = Self.temporaryFile()

        await #expect(throws: SyncConnectionError.status(status)) {
            try await connection.download("/d/token/1", to: file)
        }
        #expect(server.requests.count == 1)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func anAnswerWithoutALengthFails() async throws {
        let server = try await FakeEncryptedHTTPServer(psk: Self.key) { _ in
            .init("HTTP/1.1 200 OK\r\n\r\n", body: Data("song".utf8))
        }
        defer { server.stop() }
        let connection = Self.connection(to: server)
        defer { connection.invalidate() }

        await #expect(throws: SyncConnectionError.badAnswer) {
            try await connection.download("/d/token/1", to: Self.temporaryFile())
        }
    }

    @Test func aWrongKeyGetsNothing() async throws {
        let server = try await FakeEncryptedHTTPServer(psk: Self.key) { _ in .init("") }
        defer { server.stop() }
        let connection = Self.connection(to: server, psk: Psk(identity: "d1:test", key: Data(repeating: 7, count: 32)))
        defer { connection.invalidate() }

        await #expect(throws: SyncConnectionError.encryptionFailed) {
            try await connection.download("/d/token/1", to: Self.temporaryFile())
        }
        #expect(server.requests.isEmpty)
    }

    /// Without the pairing, it's not tried in the clear instead.
    @Test func withoutThePairingNothingIsAskedFor() async throws {
        let http = try await FakeHTTPServer(body: Data("song".utf8))
        defer { http.stop() }
        let connection = ClementineSyncConnection(
            serverID: "s", manifests: SyncManifests(), send: { _ in },
            server: { Endpoint(host: "127.0.0.1", port: http.port) }, isEncrypted: { true }, psk: { nil })
        defer { connection.invalidate() }

        await #expect(throws: SyncConnectionError.notPaired) {
            try await connection.download("/d/token/1", to: Self.temporaryFile())
        }
        #expect(http.paths.isEmpty)
    }

    @Test func stopsWhenCancelled() async throws {
        // Sends the start of the song and then nothing more.
        let server = try await FakeEncryptedHTTPServer(psk: Self.key) { _ in
            .init("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n", body: Data("0123".utf8), closes: false)
        }
        defer { server.stop() }
        let connection = Self.connection(to: server)
        defer { connection.invalidate() }
        let file = Self.temporaryFile()

        let download = Task { try await connection.download("/d/token/1", to: file) }
        try await eventually { (try? Data(contentsOf: file)) == Data("0123".utf8) }
        download.cancel()
        await #expect(throws: CancellationError.self) {
            try await download.value
        }
    }

    @Test func readsTheStartOfAnAnswer() {
        let answer = HTTPAnswer(head: Data("HTTP/1.1 206 Partial Content\r\nETag: \"a:b\"\r\ncontent-length:6".utf8))
        #expect(answer?.status == 206)
        #expect(answer?.header("etag") == "\"a:b\"")
        #expect(answer?.header("Content-Length") == "6")
        #expect(HTTPAnswer(head: Data("nonsense".utf8)) == nil)
        #expect(HTTPAnswer(head: Data("HTTP/1.1 200 OK\r\nnonsense".utf8)) == nil)
    }

    @Test func asksForThePathAndQuery() throws {
        let url = try #require(URL(string: "http://[fe80::1%25en0]:5500/a/b%20c?t=1"))
        let request = String(decoding: EncryptedHTTP.request(url, headers: [("Range", "bytes=1-")]), as: UTF8.self)
        #expect(request.hasPrefix("GET /a/b%20c?t=1 HTTP/1.1\r\nHost: "))
        #expect(request.hasSuffix("\r\nConnection: close\r\nRange: bytes=1-\r\n\r\n"))
    }
}

/// Clementine's HTTP server as a paired phone reaches it: inside TLS, with `psk`.
final class FakeEncryptedHTTPServer: Sendable {
    struct Reply: Sendable {
        let bytes: Data
        /// Whether it closes the connection afterwards, as Clementine does.
        let closes: Bool

        init(_ head: String, body: Data = Data(), closes: Bool = true) {
            bytes = Data(head.utf8) + body
            self.closes = closes
        }
    }

    private let listener: NWListener
    private let state = Mutex((requests: [String](), clients: [MessageChannel]()))

    init(psk: Psk, answer: @escaping @Sendable (String) -> Reply) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        let ready = AsyncStream<Void>.makeStream()
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.continuation.yield() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            let client = MessageChannel(accepted: connection, psk: psk)
            self?.state.withLock { $0.clients.append(client) }
            Task {
                do {
                    try await client.acceptHandshake()
                    var received = Data()
                    while received.range(of: Data("\r\n\r\n".utf8)) == nil {
                        received.append(try await client.receiveBytes(timeout: .seconds(5)))
                    }
                    let request = String(decoding: received, as: UTF8.self)
                    self?.state.withLock { $0.requests.append(request) }
                    let reply = answer(request)
                    try await client.send(bytes: reply.bytes, final: reply.closes)
                    if reply.closes { client.cancel() }
                } catch {
                    client.cancel()
                }
            }
        }
        listener.start(queue: .global())
        for await _ in ready.stream { break }
    }

    var endpoint: Endpoint {
        Endpoint(host: "127.0.0.1", port: listener.port!.rawValue)
    }

    /// The requests that came so far, as they were sent.
    var requests: [String] {
        state.withLock { $0.requests }
    }

    func stop() {
        listener.cancel()
        for client in state.withLock({ $0.clients }) {
            client.cancel()
        }
    }
}
