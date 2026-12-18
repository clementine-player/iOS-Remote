import Foundation

/// How pairing with a Clementine went.
public enum PairingResult: Sendable, Equatable {
    /// Paired: the pairing is what to store.
    case paired(Pairing)
    /// Nothing answered, or the connection dropped before TLS got anywhere.
    case cantConnect
    /// The handshake failed: a wrong or expired code, or not that Clementine.
    case codeNotTaken
    /// Clementine took the code but refused to pair, as an expired code does.
    case refused
    /// Paired with a Clementine other than the one the link named. Nothing was stored.
    case otherServer
}

/// Pairs this phone with a Clementine over its pairing code or link, as "Pairing" in Clementine's
/// docs/remote-protocol.md describes: a TLS handshake with a ``Psk`` made from the code, then
/// REQUEST_PAIR, answered with PAIRED and this phone's device secret.
public enum PairingClient {
    static let timeout: Duration = .seconds(10)

    /// Pairs over `psk`, which is the code's or the link's. With `expectedServerID` from a link, a
    /// different Clementine's answer is refused. `replacesDeviceID` is the device id this phone
    /// held for the same Clementine, if any, so Clementine replaces that record.
    public static func pair(
        endpoint: Endpoint, psk: Psk, clientName: String, expectedServerID: String? = nil,
        replacesDeviceID: String? = nil
    ) async -> PairingResult {
        let channel = MessageChannel(endpoint: endpoint, psk: psk)
        defer { channel.cancel() }
        do {
            try await channel.open(timeout: timeout)
        } catch ChannelError.handshakeFailed {
            return .codeNotTaken
        } catch {
            return .cantConnect
        }
        return await pair(
            over: channel, clientName: clientName, expectedServerID: expectedServerID,
            replacesDeviceID: replacesDeviceID)
    }

    /// Pairs over `channel`, which is open. Apple's TLS can't say which key exchange it used, so
    /// the pairing records none.
    static func pair(
        over channel: MessageChannel, clientName: String, expectedServerID: String?, replacesDeviceID: String?
    ) async -> PairingResult {
        let request = RemoteMessage(.requestPair) {
            $0.requestPair.clientName = clientName
            $0.requestPair.platform = .ios
            if let replacesDeviceID {
                $0.requestPair.replacesDeviceID = replacesDeviceID
            }
        }
        let reply: RemoteMessage
        do {
            try await channel.send(request)
            reply = try await channel.receive(timeout: timeout)
        } catch {
            return .cantConnect
        }
        switch reply.type {
        case .disconnect:
            return reply.responseDisconnect.reasonDisconnect == .pairingRefused ? .refused : .cantConnect
        case .paired:
            let paired = reply.responsePaired
            guard paired.deviceSecret.count == RemoteKeys.keySize, !paired.deviceID.isEmpty,
                  !paired.serverID.isEmpty else { return .cantConnect }
            if let expectedServerID, paired.serverID != expectedServerID {
                return .otherServer
            }
            return .paired(Pairing(
                serverID: paired.serverID, deviceID: paired.deviceID, secret: paired.deviceSecret,
                deliveredOverGroup: 0))
        default:
            return .cantConnect
        }
    }
}
