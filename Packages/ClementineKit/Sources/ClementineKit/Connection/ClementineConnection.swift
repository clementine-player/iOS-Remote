import Foundation
import Synchronization

/// The app's connection to Clementine: connects, reports what Clementine sends, and keeps the
/// connection up, reconnecting when Clementine goes quiet or the network drops.
public actor ClementineConnection {

    public enum Event: Sendable {
        /// Connected, and the connect request sent.
        case connected
        /// A message from Clementine.
        case message(RemoteMessage)
        /// The connection was lost, and the app is trying to reconnect.
        case reconnecting
        /// Reconnected after [reconnecting].
        case reconnected
        /// The connection has ended, for good.
        case closed(CloseReason)
    }

    public enum CloseReason: Sendable, Equatable {
        /// The app disconnected.
        case requested
        /// Couldn't connect at all.
        case couldNotConnect
        /// What answered at a paired Clementine's address failed the TLS handshake: it couldn't
        /// prove it's that Clementine, as after reinstalling it, or if it's something else.
        case identityChanged
        /// iOS refused the local network permission, which connecting to this address needs.
        case localNetworkDenied
        /// Clementine closed the connection, for this reason if it gave one.
        case disconnected(DisconnectReason?)
        /// Too many wrong auth codes have come from this phone, so Clementine won't check one for
        /// this long, if it said.
        case tooManyWrongAuthCodes(retryAfter: Duration?)
        /// The connection was lost and couldn't be restored.
        case lost
        /// Clementine is too old.
        case oldProtocol
        /// Clementine sent something that isn't a message.
        case invalidData
    }

    public struct Configuration: Sendable {
        /// Clementine sends a keep-alive every 10 seconds; nothing for this long means it's gone.
        public var keepAliveTimeout: Duration = .seconds(25)
        public var connectTimeout: Duration = .seconds(3)
        public var maxReconnects = 5
        public var reconnectDelay: Duration = .seconds(1)

        public init() {}
    }

    public let endpoint: Endpoint
    public let authCode: Int32
    /// Offered when connecting, so Clementine can play on this device.
    public let renderer: RendererCapabilities?
    public nonisolated let events: AsyncStream<Event>

    private let configuration: Configuration
    private let eventsContinuation: AsyncStream<Event>.Continuation
    private let resolvedEndpointLock = Mutex<Endpoint?>(nil)
    private let encryptedLock = Mutex(false)
    private var channel: MessageChannel?
    private var lastHeard = ContinuousClock.now
    /// Whether Clementine has sent anything on this connection yet.
    private var hasHeard = false
    /// Reconnections since Clementine last sent anything: one that accepts the connection and
    /// closes it straight away would otherwise be reconnected to forever.
    private var reconnectsUnheard = 0
    private var closed = false
    private var runTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    /// Bytes of the channels closed already.
    private var earlierBytes = (sent: 0, received: 0)

    /// The literal IP endpoint of the active TCP socket, once connected. Stored in a Mutex so
    /// `@MainActor` callers can read it synchronously without an actor hop; `MediaHttpServer`
    /// requires HTTP requests to come from the same IP as the TCP socket.
    public nonisolated var resolvedEndpoint: Endpoint? {
        resolvedEndpointLock.withLock { $0 }
    }

    /// Whether the current channel is inside TLS, over this phone's pairing, rather than in the
    /// clear. In a Mutex for the same reason as `resolvedEndpoint`.
    public nonisolated var isEncrypted: Bool {
        encryptedLock.withLock { $0 }
    }

    public init(
        endpoint: Endpoint, authCode: Int32, renderer: RendererCapabilities? = nil,
        configuration: Configuration = Configuration()
    ) {
        self.endpoint = endpoint
        self.authCode = authCode
        self.renderer = renderer
        self.configuration = configuration
        (events, eventsContinuation) = AsyncStream.makeStream(of: Event.self)
    }

    /// Connects. With [sendPlaylistSongs], Clementine sends the active playlist's songs too.
    public func start(sendPlaylistSongs: Bool = true) {
        guard runTask == nil, !closed else { return }
        runTask = Task { await run(sendPlaylistSongs: sendPlaylistSongs) }
    }

    /// Sends a command. If the connection has dropped, the message is lost, and the connection
    /// reconnects.
    public func send(_ message: RemoteMessage) async {
        guard let channel, !closed else { return }
        do {
            try await channel.send(message)
        } catch {
            // The read loop sees the connection fail and reconnects.
            channel.cancel()
        }
    }

    /// Says goodbye to Clementine and closes the connection.
    public func disconnect() async {
        guard !closed else { return }
        if let channel {
            try? await channel.send(RemoteMessage(.disconnect))
        }
        finish(.requested)
    }

    /// Bytes sent and received since connecting, across reconnections.
    public var byteCounts: (sent: Int, received: Int) {
        let current = channel?.byteCounts ?? (sent: 0, received: 0)
        return (earlierBytes.sent + current.sent, earlierBytes.received + current.received)
    }

    private func run(sendPlaylistSongs: Bool) async {
        var channel: MessageChannel
        do {
            channel = try await open(sendPlaylistSongs: sendPlaylistSongs)
        } catch ChannelError.localNetworkDenied {
            finish(.localNetworkDenied)
            return
        } catch ChannelError.handshakeFailed {
            finish(.identityChanged)
            return
        } catch is CancellationError {
            finish(.requested)
            return
        } catch {
            finish(.couldNotConnect)
            return
        }
        // finish() can run while open() is awaiting NWConnection; discard the new channel
        // instead of installing a live socket and watchdog after close.
        guard !closed else {
            channel.cancel()
            return
        }
        use(channel)
        eventsContinuation.yield(.connected)
        startWatchdog()

        while !closed {
            do {
                let message = try await channel.receive()
                lastHeard = .now
                hasHeard = true
                reconnectsUnheard = 0
                if message.type == .disconnect {
                    finish(Self.closeReason(message.responseDisconnect))
                    return
                }
                if message.type == .info, !channel.isEncrypted,
                   PairedConnections.pairedButInTheClear(
                       serverID: message.responseClementineInfo.serverID, at: endpoint) {
                    // A Clementine this phone is paired with, at an address it wasn't known at:
                    // nothing it said in the clear is used, and the connection is made again
                    // inside TLS.
                    retire(channel)
                    do {
                        channel = try await open(sendPlaylistSongs: sendPlaylistSongs)
                    } catch ChannelError.handshakeFailed {
                        finish(.identityChanged)
                        return
                    } catch is CancellationError {
                        finish(.requested)
                        return
                    } catch {
                        finish(.couldNotConnect)
                        return
                    }
                    guard !closed else {
                        channel.cancel()
                        return
                    }
                    use(channel)
                    continue
                }
                if message.type != .keepAlive {
                    eventsContinuation.yield(.message(message))
                }
            } catch ProtocolError.oldProtocol {
                finish(.oldProtocol)
                return
            } catch ProtocolError.invalidData, ProtocolError.invalidLength {
                finish(.invalidData)
                return
            } catch {
                if closed {
                    return
                }
                if !hasHeard {
                    // Clementine closed the connection without a word: it won't take this one.
                    finish(.couldNotConnect)
                    return
                }
                reconnectsUnheard += 1
                guard reconnectsUnheard <= configuration.maxReconnects, let restored = await reconnect() else {
                    finish(.lost)
                    return
                }
                channel = restored
            }
        }
    }

    private func reconnect() async -> MessageChannel? {
        eventsContinuation.yield(.reconnecting)
        retire(channel)
        for attempt in 0..<configuration.maxReconnects {
            if attempt > 0 {
                try? await Task.sleep(for: configuration.reconnectDelay)
            }
            if closed {
                return nil
            }
            if let channel = try? await open(sendPlaylistSongs: false) {
                // Avoid reviving a connection closed while open() was in flight.
                guard !closed else {
                    channel.cancel()
                    return nil
                }
                use(channel)
                eventsContinuation.yield(.reconnected)
                return channel
            }
        }
        return nil
    }

    private func open(sendPlaylistSongs: Bool) async throws -> MessageChannel {
        try Task.checkCancellation()
        let psk = PairedConnections.psk(for: endpoint)
        let channel = MessageChannel(endpoint: endpoint, psk: psk)
        do {
            try await channel.open(timeout: configuration.connectTimeout)
            PairedConnections.opened(channel, with: psk, to: endpoint)
            try await channel.send(Messages.connect(
                authCode: authCode, sendPlaylistSongs: sendPlaylistSongs, downloader: false, renderer: renderer))
            return channel
        } catch {
            channel.cancel()
            throw error
        }
    }

    private func use(_ channel: MessageChannel) {
        self.channel = channel
        resolvedEndpointLock.withLock { $0 = channel.remoteEndpoint ?? endpoint }
        encryptedLock.withLock { $0 = channel.isEncrypted }
        lastHeard = .now
    }

    private func retire(_ channel: MessageChannel?) {
        guard let channel else { return }
        channel.cancel()
        let bytes = channel.byteCounts
        earlierBytes.sent += bytes.sent
        earlierBytes.received += bytes.received
        if self.channel === channel {
            self.channel = nil
        }
    }

    /// Drops a connection Clementine has stopped talking on, so the read loop reconnects.
    private func startWatchdog() {
        watchdogTask = Task { [configuration] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if checkKeepAlive(timeout: configuration.keepAliveTimeout) {
                    return
                }
            }
        }
    }

    /// Returns true once closed.
    private func checkKeepAlive(timeout: Duration) -> Bool {
        if closed {
            return true
        }
        if ContinuousClock.now - lastHeard > timeout, let channel {
            lastHeard = .now
            channel.cancel()
        }
        return false
    }

    private static func closeReason(_ disconnect: Pb_Remote_ResponseDisconnect) -> CloseReason {
        guard disconnect.hasReasonDisconnect else { return .disconnected(nil) }
        if disconnect.reasonDisconnect == .tooManyWrongAuthCodes {
            return .tooManyWrongAuthCodes(retryAfter: disconnect.retryAfter)
        }
        return .disconnected(disconnect.reasonDisconnect)
    }

    private func finish(_ reason: CloseReason) {
        guard !closed else { return }
        closed = true
        // Cancel runTask alongside watchdogTask so in-flight open()/reconnect() calls abort
        // immediately rather than continuing after closed = true.
        runTask?.cancel()
        runTask = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        retire(channel)
        eventsContinuation.yield(.closed(reason))
        eventsContinuation.finish()
    }
}
