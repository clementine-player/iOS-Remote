import Foundation
import Network

/// The start of an answer from Clementine's HTTP server.
struct HTTPAnswer: Equatable {
    let status: Int
    /// By lower case name.
    private let headers: [String: String]

    /// Reads the lines before the blank line that ends them. Nil if they aren't HTTP.
    init?(head: Data) {
        // CRLF is a single Character, so it's split on as one.
        let lines = String(decoding: head, as: UTF8.self).split(separator: "\r\n", omittingEmptySubsequences: true)
        guard let first = lines.first else { return nil }
        let words = first.split(separator: " ", maxSplits: 2)
        guard words.count >= 2, words[0].hasPrefix("HTTP/1."), let status = Int(words[1]) else { return nil }
        self.status = status
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            headers[line[..<colon].lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        self.headers = headers
    }

    func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// HTTP inside TLS with a paired Clementine, as "Media" in its docs/remote-protocol.md describes:
/// the same port and key as the remote protocol. URLSession can't do it, as Apple's TLS can't use
/// the key (see [TlsSession]).
enum EncryptedHTTP {
    /// More than Clementine ever sends before a body.
    private static let maxHeadSize = 64 * 1024
    /// How long Clementine can go without sending anything.
    private static let idleTimeout = Duration.seconds(30)

    /// GETs `url`, connecting to its port on `host` with `psk`. Hands `onAnswer` the start of the
    /// answer, whatever its status, and then `onBody` the body as it comes. Either can throw to
    /// give up. Throws unless the whole body came.
    static func get(
        _ url: URL, host: String, psk: Psk, headers: [(name: String, value: String)],
        onAnswer: (HTTPAnswer) throws -> Void, onBody: (Data) throws -> Void
    ) async throws {
        let port = url.port.flatMap(UInt16.init(exactly:)) ?? 80
        let channel = MessageChannel(endpoint: Endpoint(host: host, port: port), psk: psk)
        defer { channel.cancel() }
        do {
            try await channel.open()
            try await channel.send(bytes: request(url, headers: headers))
            let (answer, start) = try await readHead(from: channel)
            var body = start
            try onAnswer(answer)
            // Clementine always says how long what it sends is. Without that, a download cut
            // short would look whole.
            guard var remaining = answer.header("Content-Length").flatMap(Int64.init), remaining >= 0 else {
                throw SyncConnectionError.badAnswer
            }
            while remaining > 0 {
                if body.isEmpty {
                    body = try await channel.receiveBytes(timeout: idleTimeout)
                }
                let part = body.prefix(Int(clamping: remaining))
                try onBody(part)
                remaining -= Int64(part.count)
                body = Data()
            }
        } catch ChannelError.handshakeFailed {
            throw SyncConnectionError.encryptionFailed
        } catch is ChannelError {
            throw SyncConnectionError.connectionLost
        } catch is NWError {
            throw SyncConnectionError.connectionLost
        }
    }

    static func request(_ url: URL, headers: [(name: String, value: String)]) -> Data {
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
        var target = parts?.percentEncodedPath ?? ""
        if target.isEmpty { target = "/" }
        if let query = parts?.percentEncodedQuery { target += "?\(query)" }
        var lines = [
            "GET \(target) HTTP/1.1",
            "Host: \(parts?.encodedHost ?? "")\(url.port.map { ":\($0)" } ?? "")",
            "Connection: close",
        ]
        lines += headers.map { "\($0.name): \($0.value)" }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    /// The start of the answer, and what came of the body with it.
    private static func readHead(from channel: MessageChannel) async throws -> (HTTPAnswer, Data) {
        var received = Data()
        while true {
            received.append(try await channel.receiveBytes(timeout: idleTimeout))
            if let end = received.range(of: Data("\r\n\r\n".utf8)) {
                guard let answer = HTTPAnswer(head: received[..<end.lowerBound]) else {
                    throw SyncConnectionError.badAnswer
                }
                return (answer, Data(received[end.upperBound...]))
            }
            guard received.count <= maxHeadSize else { throw SyncConnectionError.badAnswer }
        }
    }
}
