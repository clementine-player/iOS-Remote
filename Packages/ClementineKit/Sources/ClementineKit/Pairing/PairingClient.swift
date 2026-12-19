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

    /// Pairs by `pair` at each of `hosts` in turn, as a pairing link lists them, until one answers:
    /// a host that can't be reached, or that fails the handshake, may be an address the computer
    /// no longer has, or another computer. Says where it stopped, and how that went; a failed
    /// handshake comes before nothing answering, as more likely the reason.
    public static func pairAtFirst(
        _ hosts: [String], pair: @Sendable (String) async -> PairingResult
    ) async -> (String, PairingResult) {
        var failed: (String, PairingResult)?
        for host in hosts {
            let result = await pair(host)
            switch result {
            case .cantConnect:
                if failed == nil {
                    failed = (host, result)
                }
            case .codeNotTaken:
                if failed?.1 != .codeNotTaken {
                    failed = (host, result)
                }
            default:
                return (host, result)
            }
        }
        return failed ?? (hosts[0], .cantConnect)
    }

    /// Asks the Clementine at `endpoint` for a new device secret over `pairing`'s own key, as
    /// "Re-keying and new algorithms" in Clementine's docs/remote-protocol.md describes. Returns
    /// the pairing to store, or nil if the connection didn't use a group that makes a new secret
    /// worth having (see ``Pairing/shouldRekey(over:)``) or anything went wrong. Clementine keeps
    /// taking the old secret until a handshake uses the new one, so failing here loses nothing.
    public static func rekey(_ pairing: Pairing, at endpoint: Endpoint) async -> Pairing? {
        await rekey(pairing, at: endpoint, psk: pairing.newPsk())
    }

    /// Re-keys over `psk`, which tests choose.
    static func rekey(_ pairing: Pairing, at endpoint: Endpoint, psk: Psk) async -> Pairing? {
        let channel = MessageChannel(endpoint: endpoint, psk: psk)
        defer { channel.cancel() }
        let reply: RemoteMessage
        do {
            try await channel.open(timeout: timeout)
            guard pairing.shouldRekey(over: channel.tlsGroupCode) else { return nil }
            try await channel.send(RemoteMessage(.requestPair) { $0.requestPair.platform = .ios })
            reply = try await channel.receive(timeout: timeout)
        } catch {
            return nil
        }
        let paired = reply.responsePaired
        // The same record, in the same Clementine, with a new secret.
        guard reply.type == .paired, paired.deviceSecret.count == RemoteKeys.keySize,
              paired.deviceID == pairing.deviceID, paired.serverID == pairing.serverID else { return nil }
        return Pairing(
            serverID: pairing.serverID, deviceID: pairing.deviceID, secret: paired.deviceSecret,
            deliveredOverGroup: channel.tlsGroupCode)
    }

    /// Pairs over `channel`, which is open, recording the key exchange group its TLS used.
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
                deliveredOverGroup: channel.tlsGroupCode))
        default:
            return .cantConnect
        }
    }
}
