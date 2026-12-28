import Foundation
import Network
import os
import Synchronization

public enum ChannelError: Error, Sendable {
    /// Couldn't connect in time, or at all.
    case couldNotConnect
    /// Connected, but the TLS handshake failed: Clementine didn't take the key, what answered
    /// didn't speak TLS, or OpenSSL couldn't do the handshake. Not a connection closed or reset
    /// without a word, which is [couldNotConnect].
    case handshakeFailed
    /// iOS refused the local network permission, which connecting to this address needs.
    case localNetworkDenied
    /// The other side closed the connection, or it was cancelled.
    case closed
    /// Timed out waiting for a message.
    case timedOut
}

/// A TCP connection to Clementine carrying framed messages, in the clear or inside TLS. Inside TLS
/// it can carry HTTP instead (see [EncryptedHTTP]).
public final class MessageChannel: Sendable {
    public let endpoint: Endpoint

    private static let log = Logger(subsystem: "org.clementine-player.remote", category: "Connection")
    /// The most to take from the network at once, for TLS.
    private static let receiveSize = 64 * 1024

    private let connection: NWConnection
    /// TLS over the TCP connection, when the channel has a key.
    private let tls: TlsSession?
    /// Set up to have TLS, but OpenSSL couldn't, so opening fails.
    private let tlsUnavailable: Bool
    private let queue = DispatchQueue(label: "org.clementine-player.remote.channel")
    private let counters = Mutex((sent: 0, received: 0))
    private let connectedEndpoint = Mutex<Endpoint?>(nil)
    /// Whether its bytes count towards the app's [Traffic]: not for the Clementine end in tests.
    private let countsTraffic: Bool

    /// A channel to `endpoint`, in the clear, or with `psk` over TLS 1.3.
    public init(endpoint: Endpoint, psk: Psk? = nil) {
        self.endpoint = endpoint
        let port = NWEndpoint.Port(rawValue: endpoint.port) ?? NWEndpoint.Port(rawValue: RemoteProtocol.defaultPort)!
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 3
        connection = NWConnection(
            host: NWEndpoint.Host(endpoint.host), port: port, using: NWParameters(tls: nil, tcp: tcp))
        tls = psk.flatMap { TlsSession(client: $0) }
        tlsUnavailable = psk != nil && tls == nil
        countsTraffic = true
    }

    /// A channel on a connection accepted by a listener (in tests), started straight away. With
    /// `psk`, it's Clementine's end of TLS: call [acceptHandshake] before anything else.
    init(accepted connection: NWConnection, psk: Psk? = nil) {
        endpoint = Endpoint(host: "client")
        self.connection = connection
        tls = psk.flatMap { TlsSession(server: $0) }
        tlsUnavailable = psk != nil && tls == nil
        countsTraffic = false
        connection.start(queue: queue)
    }

    /// Whether the channel is inside TLS, rather than in the clear.
    public var isEncrypted: Bool {
        tls != nil || tlsUnavailable
    }

    /// The key exchange group TLS used, such as "X25519MLKEM768": empty in the clear.
    var tlsGroup: String {
        tls?.group ?? ""
    }

    /// That group's TLS code point, as a pairing records it: 0 in the clear, or for a group the
    /// app doesn't know.
    var tlsGroupCode: Int {
        TlsGroups.code(named: tlsGroup)
    }

    /// Bytes sent and received so far, framing included.
    public var byteCounts: (sent: Int, received: Int) {
        counters.withLock { $0 }
    }

    /// The literal IP endpoint the underlying socket actually connected to, once ready.
    public var remoteEndpoint: Endpoint? {
        connectedEndpoint.withLock { $0 }
    }

    /// Connects, giving up after [timeout], and does the TLS handshake if it has a key, giving up
    /// on that after [timeout] too.
    public func open(timeout: Duration = .seconds(3)) async throws {
        try await connect(timeout: timeout)
        if tls != nil || tlsUnavailable {
            try await handshake(timeout: timeout)
        }
    }

    /// Clementine's end of the TLS handshake, on an accepted channel (in tests).
    func acceptHandshake(timeout: Duration = .seconds(3)) async throws {
        try await handshake(timeout: timeout)
    }

    private func connect(timeout: Duration) async throws {
        try Task.checkCancellation()
        // NWConnection may never emit .cancelled if cancelled before start() or after clearing
        // stateUpdateHandler, and onCancel can race with storing the continuation.
        // ContinuationWaiter ensures exactly-once resumption across timeout, cancel, and state.
        let waiter = ContinuationWaiter<Void>()
        let finish: @Sendable (Result<Void, Error>) -> Void = { [connection] result in
            guard let continuation = waiter.finish() else { return }
            connection.stateUpdateHandler = nil
            switch result {
            case .success:
                if let resolved = Self.resolvedEndpoint(
                    from: connection.currentPath?.remoteEndpoint, fallbackPort: self.endpoint.port) {
                    self.connectedEndpoint.withLock { $0 = resolved }
                }
                continuation.resume()
            case .failure(let error):
                connection.cancel()
                continuation.resume(throwing: error)
            }
        }
        waiter.setTimer(Task {
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            finish(.failure(ChannelError.couldNotConnect))
        })

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard waiter.store(continuation) else {
                    connection.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                connection.stateUpdateHandler = { [connection] state in
                    switch state {
                    case .ready:
                        finish(.success(()))
                    case .failed:
                        finish(.failure(ChannelError.couldNotConnect))
                    case .cancelled:
                        finish(.failure(ChannelError.couldNotConnect))
                    case .waiting:
                        // Refused or unreachable: Network would keep retrying.
                        let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                        finish(.failure(denied ? ChannelError.localNetworkDenied : ChannelError.couldNotConnect))
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            if let continuation = waiter.cancel() {
                connection.stateUpdateHandler = nil
                connection.cancel()
                continuation.resume(throwing: CancellationError())
            } else {
                connection.cancel()
            }
        }
    }

    public func send(_ message: RemoteMessage, final: Bool = false) async throws {
        try await send(bytes: try Framing.encode(message), final: final)
    }

    /// Sends `data` as it is.
    func send(bytes data: Data, final: Bool = false) async throws {
        try Task.checkCancellation()
        // Use ContinuationWaiter so task cancellation cancels the socket and resumes immediately
        // without waiting on or racing NWConnection's completion callback.
        let waiter = ContinuationWaiter<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard waiter.store(continuation) else {
                    connection.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                // Callers closing short-lived connections pass final=true so NWConnection sends a
                // clean TCP FIN after the disconnect frame.
                let sent = transmit(data, final: final) { error in
                    guard let continuation = waiter.finish() else { return }
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
                if !sent, let continuation = waiter.finish() {
                    connection.cancel()
                    continuation.resume(throwing: ChannelError.closed)
                }
            }
        } onCancel: {
            if let continuation = waiter.cancel() {
                connection.cancel()
                continuation.resume(throwing: CancellationError())
            } else {
                connection.cancel()
            }
        }
        counters.withLock { $0.sent += data.count }
        if countsTraffic {
            Traffic.add(sent: data.count)
        }
    }

    /// Waits for the next message. Throws [ProtocolError] for bad data, and [ChannelError.closed],
    /// [ChannelError.timedOut], or a network error when the connection ends or times out.
    public func receive(timeout: Duration? = nil) async throws -> RemoteMessage {
        let header = try await read(4, timeout: timeout)
        let length = try Framing.length(ofHeader: header)
        let body = try await read(length, timeout: timeout)
        counters.withLock { $0.received += 4 + length }
        if countsTraffic {
            Traffic.add(received: 4 + length)
        }
        return try Framing.decode(body)
    }

    /// Waits for whatever comes next inside TLS, at least a byte of it, as it is. Throws as
    /// [receive] does.
    func receiveBytes(timeout: Duration? = nil) async throws -> Data {
        guard let tls else {
            preconditionFailure("Only inside TLS")
        }
        var data = tls.takeAllPlaintext()
        if data.isEmpty {
            // The first byte, waiting for it if need be, and all that was decrypted with it.
            data = try await read(1, timeout: timeout) + tls.takeAllPlaintext()
        }
        counters.withLock { $0.received += data.count }
        if countsTraffic {
            Traffic.add(received: data.count)
        }
        return data
    }

    /// Closes the connection; waiting receives and sends fail.
    public func cancel() {
        connection.cancel()
    }

    /// Sends [data], encrypted if the channel has TLS, calling [completion] once it's gone. False
    /// if TLS couldn't encrypt it, when [completion] isn't called.
    private func transmit(
        _ data: Data, final: Bool, completion: @escaping @Sendable (NWError?) -> Void
    ) -> Bool {
        let context: NWConnection.ContentContext = final ? .finalMessage : .defaultMessage
        guard let tls else {
            connection.send(
                content: data, contentContext: context, isComplete: true,
                completion: .contentProcessed(completion))
            return true
        }
        // Encrypted and handed to the connection while TLS holds its lock, so records go in
        // the order they were encrypted in.
        let status = tls.write(data) { encrypted in
            connection.send(
                content: encrypted, contentContext: context, isComplete: true,
                completion: .contentProcessed(completion))
        }
        if case .done = status {
            return true
        }
        Self.log.error("TLS couldn't encrypt a message: \(String(describing: status), privacy: .public)")
        return false
    }

    /// Sends what TLS has to send by itself, such as its handshake.
    private func sendForTls(_ data: Data) {
        connection.send(content: data, completion: .idempotent)
    }

    private func handshake(timeout: Duration) async throws {
        guard let tls else {
            Self.log.error("OpenSSL couldn't set up TLS")
            connection.cancel()
            throw ChannelError.handshakeFailed
        }
        let deadline = ContinuousClock.now + timeout
        while true {
            switch tls.handshake(send: sendForTls) {
            case .done:
                Self.log.info("TLS with \(self.endpoint.host, privacy: .private) over \(tls.group, privacy: .public)")
                return
            case .wantInput:
                let input: Data
                do {
                    input = try await receive(
                        minimum: 1, maximum: Self.receiveSize, timeout: deadline - ContinuousClock.now)
                } catch ChannelError.timedOut {
                    throw ChannelError.couldNotConnect
                } catch ChannelError.closed, NWError.posix(.ECONNRESET) {
                    // Closed or reset without a TLS alert, as a Clementine without encryption
                    // does when our handshake isn't a message it can read. Nothing here says
                    // it's another Clementine, so it's a failure to connect: a failed handshake
                    // comes with an alert, which OpenSSL reports as refused.
                    throw ChannelError.couldNotConnect
                }
                tls.feedHandshake(input)
            case .refused(let reason):
                Self.log.notice("Clementine refused the TLS handshake: \(reason, privacy: .public)")
                await closeAfterSending()
                throw ChannelError.handshakeFailed
            case .failed(let reason):
                Self.log.error("TLS handshake failed: \(reason, privacy: .public)")
                await closeAfterSending()
                throw ChannelError.handshakeFailed
            case .closed:
                connection.cancel()
                throw ChannelError.handshakeFailed
            }
        }
    }

    /// Closes the connection once what's been given it to send has gone, such as the alert TLS
    /// sends when a handshake fails: cancelling at once can lose it, and the other side then sees
    /// only the connection close. Waits a second at most.
    private func closeAfterSending() async {
        let (sent, continuation) = AsyncStream<Void>.makeStream()
        // Sends go in order, so once the end of the stream has been processed, so has the alert.
        connection.send(
            content: nil, contentContext: .finalMessage, isComplete: true,
            completion: .contentProcessed { _ in continuation.finish() })
        let timeout = Task {
            try? await Task.sleep(for: .seconds(1))
            continuation.finish()
        }
        for await _ in sent {}
        timeout.cancel()
        connection.cancel()
    }

    /// [count] bytes of the stream: decrypted, if the channel has TLS.
    private func read(_ count: Int, timeout: Duration? = nil) async throws -> Data {
        guard let tls else {
            return try await receive(minimum: count, maximum: count, timeout: timeout)
        }
        let deadline = timeout.map { ContinuousClock.now + $0 }
        // First what OpenSSL already has: the other side's first message can arrive with the end
        // of its handshake, and then nothing more need come from the network.
        if let data = tls.takePlaintext(count) {
            return data
        }
        var input = Data()
        while true {
            switch tls.feed(input, send: sendForTls) {
            case .done, .wantInput:
                if let data = tls.takePlaintext(count) {
                    return data
                }
                input = try await receive(
                    minimum: 1, maximum: Self.receiveSize, timeout: deadline.map { $0 - ContinuousClock.now })
            case .closed:
                // What came last can arrive together with the close.
                if let data = tls.takePlaintext(count) {
                    return data
                }
                connection.cancel()
                throw ChannelError.closed
            case .refused(let reason), .failed(let reason):
                Self.log.error("TLS failed: \(reason, privacy: .public)")
                connection.cancel()
                throw ChannelError.closed
            }
        }
    }

    /// At least [minimum] and at most [maximum] bytes from the connection.
    private func receive(minimum: Int, maximum: Int, timeout: Duration? = nil) async throws -> Data {
        try Task.checkCancellation()
        if maximum == 0 {
            return Data()
        }
        if let timeout, timeout <= .zero {
            connection.cancel()
            throw ChannelError.timedOut
        }
        let waiter = ContinuationWaiter<Data>()
        if let timeout {
            waiter.setTimer(Task { [connection] in
                guard (try? await Task.sleep(for: timeout)) != nil else { return }
                // Claim the waiter first so the caller receives .timedOut rather than .closed
                // when cancelling connection triggers the receive callback.
                guard let continuation = waiter.finish() else { return }
                connection.cancel()
                continuation.resume(throwing: ChannelError.timedOut)
            })
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                guard waiter.store(continuation) else {
                    connection.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, _, error in
                    guard let continuation = waiter.finish() else { return }
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, data.count >= minimum {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: ChannelError.closed)
                    }
                }
            }
        } onCancel: {
            if let continuation = waiter.cancel() {
                connection.cancel()
                continuation.resume(throwing: CancellationError())
            } else {
                connection.cancel()
            }
        }
    }

    // MediaHttpServer authorizes /s/, /d/, and /a/ requests by comparing peer IP against the
    // protobuf socket. Extracting the literal IP prevents dual-stack Happy Eyeballs from picking
    // a different address family for HTTP; IPv4-mapped IPv6 addresses are unwrapped to plain IPv4.
    static func resolvedEndpoint(from endpoint: NWEndpoint?, fallbackPort: UInt16) -> Endpoint? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        let portValue = port.rawValue == 0 ? fallbackPort : port.rawValue
        switch host {
        case .ipv4(let address):
            return Endpoint(host: formatIPv4(address), port: portValue)
        case .ipv6(let address):
            if let ipv4 = address.asIPv4 {
                return Endpoint(host: formatIPv4(ipv4), port: portValue)
            }
            return Endpoint(host: formatIPv6(address), port: portValue)
        case .name(let name, _):
            return Endpoint(host: name, port: portValue)
        @unknown default:
            return nil
        }
    }

    private static func formatIPv4(_ address: IPv4Address) -> String {
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        return address.rawValue.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress,
                  inet_ntop(AF_INET, base, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return address.debugDescription
            }
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }

    private static func formatIPv6(_ address: IPv6Address) -> String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let baseString = address.rawValue.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress,
                  inet_ntop(AF_INET6, base, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                return address.debugDescription
            }
            return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        // Link-local IPv6 addresses need their %interface zone to connect on the right interface.
        if let interface = address.interface, !baseString.contains("%") {
            return "\(baseString)%\(interface.name)"
        }
        return baseString
    }
}

/// Ensures a `CheckedContinuation` is resumed at most once across completion, timeout, and
/// task cancellation, even when cancellation fires before the continuation is stored.
private final class ContinuationWaiter<Value: Sendable>: Sendable {
    private enum State {
        case initial
        case waiting(CheckedContinuation<Value, Error>)
        case cancelled
        case finished
    }

    private struct Storage {
        var state: State = .initial
        var timer: Task<Void, Never>?
    }

    private let storage = Mutex(Storage())

    func setTimer(_ task: Task<Void, Never>) {
        let cancelImmediately = storage.withLock { storage -> Bool in
            switch storage.state {
            case .initial, .waiting:
                storage.timer = task
                return false
            case .cancelled, .finished:
                return true
            }
        }
        if cancelImmediately {
            task.cancel()
        }
    }

    func store(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
        let (stored, timer) = storage.withLock { storage -> (Bool, Task<Void, Never>?) in
            switch storage.state {
            case .initial:
                storage.state = .waiting(continuation)
                return (true, nil)
            case .cancelled, .finished, .waiting:
                storage.state = .finished
                let timer = storage.timer
                storage.timer = nil
                return (false, timer)
            }
        }
        timer?.cancel()
        return stored
    }

    func finish() -> CheckedContinuation<Value, Error>? {
        let (continuation, timer) = storage.withLock { storage -> (CheckedContinuation<Value, Error>?, Task<Void, Never>?) in
            let timer = storage.timer
            storage.timer = nil
            switch storage.state {
            case .waiting(let continuation):
                storage.state = .finished
                return (continuation, timer)
            case .initial, .cancelled, .finished:
                storage.state = .finished
                return (nil, timer)
            }
        }
        timer?.cancel()
        return continuation
    }

    func cancel() -> CheckedContinuation<Value, Error>? {
        let (continuation, timer) = storage.withLock { storage -> (CheckedContinuation<Value, Error>?, Task<Void, Never>?) in
            let timer = storage.timer
            storage.timer = nil
            switch storage.state {
            case .initial:
                // Record early cancellation before store() runs so store() rejects the continuation.
                storage.state = .cancelled
                return (nil, timer)
            case .waiting(let continuation):
                storage.state = .finished
                return (continuation, timer)
            case .cancelled, .finished:
                return (nil, timer)
            }
        }
        timer?.cancel()
        return continuation
    }
}

extension Duration {
    public var timeInterval: TimeInterval {
        let (seconds, attoseconds) = components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
