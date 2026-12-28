import CTls
import Foundation
import Synchronization

/// TLS 1.3 with a pre-shared key for a [MessageChannel], over OpenSSL (CTls), as "TLS" in
/// Clementine's docs/remote-protocol.md describes. Apple's own TLS can't do TLS 1.3 with an
/// external pre-shared key: given one, it won't go above TLS 1.2.
///
/// It does no I/O: the channel feeds it what arrives, and it hands the channel what to send, in
/// the order it has to go, while it holds its lock.
final class TlsSession: Sendable {
    enum Status {
        case done
        case wantInput
        /// The other side sent an alert: in a handshake, it didn't take the key.
        case refused(String)
        case failed(String)
        /// The other side closed the connection.
        case closed
    }

    /// Unchecked: OpenSSL's session is only touched while [state]'s lock is held.
    private struct State: ~Copyable, @unchecked Sendable {
        let session: OpaquePointer
        /// Decrypted, and not yet taken.
        var plaintext = Data()

        deinit {
            ctls_free(session)
        }
    }

    private let state: Mutex<State>

    /// The phone's end, offering [psk]. Nil if OpenSSL couldn't set it up.
    convenience init?(client psk: Psk) {
        self.init(psk: psk) { ctls_client_new($0, $1, $2, $3) }
    }

    /// Clementine's end, taking only [psk]: for tests.
    convenience init?(server psk: Psk) {
        self.init(psk: psk) { ctls_server_new($0, $1, $2, $3) }
    }

    private init?(
        psk: Psk,
        new: (UnsafePointer<UInt8>?, Int, UnsafePointer<UInt8>?, Int) -> OpaquePointer?
    ) {
        let identity = Data(psk.identity.utf8)
        let session = psk.key.withUnsafeBytes { key in
            identity.withUnsafeBytes { identity in
                new(key.bindMemory(to: UInt8.self).baseAddress, key.count,
                    identity.bindMemory(to: UInt8.self).baseAddress, identity.count)
            }
        }
        guard let session else { return nil }
        state = Mutex(State(session: session))
    }

    /// Takes the handshake as far as it can, passing [send] what has to go to the other side.
    func handshake(send: (Data) -> Void) -> Status {
        state.withLock { state in
            let status = ctls_handshake(state.session)
            Self.flush(state.session, send)
            return Self.status(status, state.session)
        }
    }

    /// Takes in what arrived, in a handshake.
    func feedHandshake(_ data: Data) {
        state.withLock { state in
            Self.feed(data, state.session)
        }
    }

    /// Takes in what arrived after the handshake and decrypts it, passing [send] anything TLS
    /// answers with. Returns .wantInput when it has decrypted all it can.
    func feed(_ data: Data, send: (Data) -> Void) -> Status {
        state.withLock { state in
            Self.feed(data, state.session)
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                var read = 0
                let status = ctls_read(state.session, &buffer, buffer.count, &read)
                Self.flush(state.session, send)
                if status != CTLS_OK {
                    return Self.status(status, state.session)
                }
                state.plaintext.append(contentsOf: buffer[..<read])
            }
        }
    }

    /// [count] decrypted bytes, if there are that many yet.
    func takePlaintext(_ count: Int) -> Data? {
        state.withLock { state in
            guard state.plaintext.count >= count else { return nil }
            let taken = Data(state.plaintext.prefix(count))
            state.plaintext.removeFirst(count)
            return taken
        }
    }

    /// Everything decrypted and not yet taken.
    func takeAllPlaintext() -> Data {
        state.withLock { state in
            let taken = state.plaintext
            state.plaintext = Data()
            return taken
        }
    }

    /// Encrypts [data], passing [send] what to send for it.
    func write(_ data: Data, send: (Data) -> Void) -> Status {
        state.withLock { state in
            let status = data.withUnsafeBytes { bytes in
                ctls_write(state.session, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
            Self.flush(state.session, send)
            return status == CTLS_OK ? .done : Self.status(status, state.session)
        }
    }

    /// The key exchange group the handshake used, such as "X25519MLKEM768".
    var group: String {
        state.withLock { state in
            String(cString: ctls_group(state.session))
        }
    }

    private static func feed(_ data: Data, _ session: OpaquePointer) {
        data.withUnsafeBytes { bytes in
            ctls_feed(session, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        }
    }

    private static func flush(_ session: OpaquePointer, _ send: (Data) -> Void) {
        let length = ctls_output_length(session)
        guard length > 0 else { return }
        var output = Data(count: length)
        let taken = output.withUnsafeMutableBytes { bytes in
            ctls_take_output(session, bytes.bindMemory(to: UInt8.self).baseAddress, length)
        }
        send(output.prefix(taken))
    }

    private static func status(_ status: ctls_status, _ session: OpaquePointer) -> Status {
        switch status {
        case CTLS_OK:
            return .done
        case CTLS_WANT_INPUT:
            return .wantInput
        case CTLS_CLOSED:
            return .closed
        case CTLS_REFUSED:
            return .refused(lastError(session))
        default:
            return .failed(lastError(session))
        }
    }

    private static func lastError(_ session: OpaquePointer) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        ctls_last_error(session, &buffer, buffer.count)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
