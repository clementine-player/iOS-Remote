import Foundation

/// One computer shown under "On your network": a Clementine found by Bonjour, or a temporary row
/// for one being connected to or paired with before (or without) discovery finding it.
public struct ConnectServerRow: Sendable, Equatable, Identifiable {
    public enum Stage: Sendable, Equatable {
        case idle
        case connecting
        case downloadingData
        case pairing
    }

    public let name: String
    public let host: String
    public let port: UInt16
    public let isPaired: Bool
    public let stage: Stage
    public let isTemporary: Bool

    public init(
        name: String, host: String, port: UInt16, isPaired: Bool, stage: Stage, isTemporary: Bool
    ) {
        self.name = name
        self.host = host
        self.port = port
        self.isPaired = isPaired
        self.stage = stage
        self.isTemporary = isTemporary
    }

    public var id: String {
        let normalized = Self.normalizedHost(host)
        return isTemporary ? "pending:\(normalized):\(port)" : "server:\(name):\(normalized):\(port)"
    }

    public var isBusy: Bool {
        stage != .idle
    }

    public static func normalizedHost(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespaces).lowercased()
    }
}

/// The Clementine currently being connected to or paired with, so its row shows progress.
public struct ConnectProgressTarget: Sendable, Equatable {
    public let endpoint: Endpoint
    public let name: String?
    public let stage: ConnectServerRow.Stage

    public init(endpoint: Endpoint, name: String? = nil, stage: ConnectServerRow.Stage) {
        self.endpoint = endpoint
        self.name = name
        self.stage = stage
    }
}

/// Pure helpers for the Connect screen's computer list and earlier-address suggestions.
public enum ConnectList {
    /// Computes which of `servers` this device is paired with, reading `store` once rather than on
    /// every render.
    ///
    /// - A server that publishes a Zeroconf `tag` (`sid`) is paired iff that tag matches one of
    ///   the server ids in `store`; if its tag does not match, it is **not** paired, even if its
    ///   address matches.
    /// - A server that publishes no tag (nil or empty) is looked up by address and port.
    public static func pairedStatus(for servers: [DiscoveredServer], in store: PairingStore) -> [DiscoveredServer: Bool] {
        let pairedTags = Set(store.serverIDs().map { RemoteKeys.zeroconfTag(serverID: $0) })
        var result: [DiscoveredServer: Bool] = [:]
        result.reserveCapacity(servers.count)
        for server in servers {
            result[server] = isPaired(server, pairedTags: pairedTags, in: store)
        }
        return result
    }

    /// Whether `server` is paired with this device, given the precomputed `pairedTags` of all
    /// stored server ids and `store` for address/port fallback when a server publishes no tag.
    public static func isPaired(_ server: DiscoveredServer, pairedTags: Set<String>, in store: PairingStore) -> Bool {
        if let tag = server.tag, !tag.isEmpty {
            return pairedTags.contains(tag)
        }
        return store.pairing(at: Endpoint(host: server.host, port: server.port)) != nil
    }

    /// Builds the rows for "On your network", matching any active `progress` to a discovered server
    /// by address and port, or prepending a temporary row if the computer isn't in `servers`.
    public static func rows(
        servers: [DiscoveredServer],
        paired: [DiscoveredServer: Bool],
        progress: ConnectProgressTarget?
    ) -> [ConnectServerRow] {
        let targetHost = progress.map { ConnectServerRow.normalizedHost($0.endpoint.host) }
        let targetPort = progress?.endpoint.port
        var matched = false
        var rows: [ConnectServerRow] = []
        rows.reserveCapacity(servers.count + 1)

        for server in servers {
            let isMatch: Bool
            if progress != nil, !matched,
               ConnectServerRow.normalizedHost(server.host) == targetHost,
               server.port == targetPort
            {
                matched = true
                isMatch = true
            } else {
                isMatch = false
            }
            rows.append(ConnectServerRow(
                name: server.name,
                host: server.host,
                port: server.port,
                isPaired: paired[server] ?? false,
                stage: isMatch ? (progress?.stage ?? .idle) : .idle,
                isTemporary: false))
        }

        if let progress, !matched {
            let trimmedHost = progress.endpoint.host.trimmingCharacters(in: .whitespaces)
            let displayName = progress.name.flatMap { $0.isEmpty ? nil : $0 } ?? trimmedHost
            rows.insert(
                ConnectServerRow(
                    name: displayName,
                    host: trimmedHost,
                    port: progress.endpoint.port,
                    isPaired: false,
                    stage: progress.stage,
                    isTemporary: true),
                at: 0)
        }

        return rows
    }

    /// Earlier addresses to show under "Used before" in the "Enter the address" sheet: up to
    /// `limit` (5), filtered as the user types, leaving out an exact match only once `edited` is
    /// true so a prefilled address doesn't hide itself.
    public static func usedBefore(
        knownHosts: [String],
        typed: String,
        edited: Bool,
        limit: Int = 5
    ) -> [String] {
        let query = typed.trimmingCharacters(in: .whitespaces)
        let matches: [String]
        if !edited {
            matches = knownHosts.filter { !$0.isEmpty }
        } else {
            matches = knownHosts.filter { host in
                guard !host.isEmpty else { return false }
                if host.caseInsensitiveCompare(query) == .orderedSame { return false }
                return query.isEmpty || host.localizedCaseInsensitiveContains(query)
            }
        }
        return Array(matches.prefix(limit))
    }
}
