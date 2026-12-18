import Foundation

/// What a pairing link from Clementine's QR code carries, as "Pairing codes" in Clementine's
/// docs/remote-protocol.md describes:
///
///     clementine-remote://pair?v=1&host=…&host=…&port=…&id=…&secret=…
///
/// The parameters, not the scheme, are the link, so a later https link with the same query reads
/// the same way through ``init(query:)``.
public struct PairingLink: Sendable, Equatable {
    public static let scheme = "clementine-remote"
    public static let host = "pair"
    /// Hosts beyond this many are ignored: Clementine sends at most four and a .local name.
    public static let maxHosts = 8

    /// Most likely first. The app tries them in order.
    public let hosts: [String]
    public let port: UInt16
    public let serverID: String
    public let linkSecret: Data

    public init(hosts: [String], port: UInt16, serverID: String, linkSecret: Data) {
        self.hosts = hosts
        self.port = port
        self.serverID = serverID
        self.linkSecret = linkSecret
    }

    /// The link in `url`, or nil if it isn't a pairing link this app can use.
    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == Self.scheme,
              components.host?.lowercased() == Self.host,
              let query = components.percentEncodedQuery else { return nil }
        self.init(query: query)
    }

    /// The link in a query string, still percent-encoded. Unknown parameters are ignored.
    public init?(query: String) {
        var params: [String: [String]] = [:]
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            // A literal "+" stays a "+": Clementine percent-encodes everything else.
            guard let key = String(parts[0]).removingPercentEncoding,
                  let value = (parts.count > 1 ? String(parts[1]) : "").removingPercentEncoding else { return nil }
            params[key, default: []].append(value)
        }
        func single(_ key: String) -> String? {
            guard let values = params[key], values.count == 1 else { return nil }
            return values[0]
        }

        guard single("v") == "1" else { return nil }
        let hosts = (params["host"] ?? []).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .prefix(Self.maxHosts)
        guard !hosts.isEmpty,
              let portText = single("port"), let port = Int(portText), (1...65535).contains(port),
              let serverID = single("id"), !serverID.isEmpty,
              let secretText = single("secret"), let secret = Base64URL.decode(secretText),
              secret.count == RemoteKeys.keySize else { return nil }
        self.init(hosts: Array(hosts), port: UInt16(port), serverID: serverID, linkSecret: secret)
    }

    /// The PSK that pairs over this link.
    public var psk: Psk {
        Psk(identity: RemoteKeys.linkIdentity, key: RemoteKeys.linkKey(linkSecret: linkSecret))
    }
}
