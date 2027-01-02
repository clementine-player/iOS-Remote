/// The Clementine that connecting automatically looks for on the network when it isn't at its
/// saved address. One this phone is paired with is known by the tag of its server id that it
/// publishes (the Zeroconf `sid`), which stays the same when its address or name changes; one that
/// publishes no tag, or one this phone isn't paired with, by its network name. A server that
/// publishes another tag isn't it, whatever it's called. The tag is only a hint: connecting to a
/// paired Clementine goes inside TLS, and the handshake is what's trusted.
public struct AutoConnectTarget: Sendable, Equatable {
    /// Its network name, if it was picked from the network.
    public var name: String?
    private var tag: String?
    /// An address not to take it at, as after the connection there was lost.
    private var notAt: Endpoint?

    /// Looks for the Clementine called `name`, or paired as `serverID`, anywhere but `notAt`.
    public init(name: String?, serverID: String?, notAt: Endpoint? = nil) {
        self.name = name
        tag = serverID.map { RemoteKeys.zeroconfTag(serverID: $0) }
        self.notAt = notAt
    }

    /// Whether `server` is the Clementine looked for.
    public func matches(_ server: DiscoveredServer) -> Bool {
        if let notAt, notAt == Endpoint(host: server.host, port: server.port) { return false }
        if let tag, let serverTag = server.tag { return serverTag == tag }
        return name != nil && server.name == name
    }
}
