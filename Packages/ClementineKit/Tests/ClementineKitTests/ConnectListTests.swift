import Foundation
import Testing
@testable import ClementineKit

struct ConnectListTests {
    private let secret = Data(repeating: 0x42, count: 32)

    private func makeStore() -> PairingStore {
        let store = PairingStore(storage: MemoryPairingStorage())
        store.put(Pairing(
            serverID: "zem-id",
            deviceID: "AAAAAAAAAAAAAAAAAAAAAA",
            secret: secret,
            deliveredOverGroup: TlsGroups.x25519MLKEM768))
        store.rememberAddress("zem-id", at: Endpoint(host: "192.168.1.20", port: 5500))
        return store
    }

    // MARK: - Paired check

    @Test func pairedServerMatchesByZeroconfTagEvenAtNewAddress() {
        let store = makeStore()
        let server = DiscoveredServer(
            name: "living-room",
            host: "192.168.1.99",
            port: 5501,
            tag: RemoteKeys.zeroconfTag(serverID: "zem-id"))
        let status = ConnectList.pairedStatus(for: [server], in: store)
        #expect(status[server] == true)
    }

    @Test func unpairedServerWithUnknownTagIsNotPaired() {
        let store = makeStore()
        let server = DiscoveredServer(
            name: "study",
            host: "192.168.1.21",
            port: 5500,
            tag: RemoteKeys.zeroconfTag(serverID: "marvin-id"))
        let status = ConnectList.pairedStatus(for: [server], in: store)
        #expect(status[server] == false)
    }

    @Test func mismatchedTagIsNotPairedEvenWhenAddressAndPortMatch() {
        let store = makeStore()
        let server = DiscoveredServer(
            name: "living-room",
            host: "192.168.1.20",
            port: 5500,
            tag: RemoteKeys.zeroconfTag(serverID: "other-server-id"))
        let status = ConnectList.pairedStatus(for: [server], in: store)
        #expect(status[server] == false)
    }

    @Test func serverWithoutTagFallsBackToAddressAndPort() {
        let store = makeStore()
        let matching = DiscoveredServer(name: "living-room", host: "192.168.1.20", port: 5500, tag: nil)
        let wrongPort = DiscoveredServer(name: "living-room-2", host: "192.168.1.20", port: 5501, tag: nil)
        let wrongHost = DiscoveredServer(name: "kitchen", host: "192.168.1.25", port: 5500, tag: "")
        let status = ConnectList.pairedStatus(for: [matching, wrongPort, wrongHost], in: store)
        #expect(status[matching] == true)
        #expect(status[wrongPort] == false)
        #expect(status[wrongHost] == false)
    }

    // MARK: - Progress row matching and merging

    @Test func matchesListedComputerByAddressAndPort() {
        let livingRoom = DiscoveredServer(name: "living-room", host: "192.168.1.20", port: 5500)
        let study = DiscoveredServer(name: "study", host: "192.168.1.21", port: 5501)
        let rows = ConnectList.rows(
            servers: [livingRoom, study],
            paired: [livingRoom: true, study: false],
            progress: ConnectProgressTarget(
                endpoint: Endpoint(host: "192.168.1.21", port: 5501),
                name: "study",
                stage: .connecting))

        #expect(rows.count == 2)
        #expect(rows[0].name == "living-room")
        #expect(rows[0].stage == .idle)
        #expect(rows[0].isPaired == true)
        #expect(rows[1].name == "study")
        #expect(rows[1].stage == .connecting)
        #expect(rows[1].isTemporary == false)
    }

    @Test func doesNotMatchListedComputerWithDifferentPort() {
        let livingRoom = DiscoveredServer(name: "living-room", host: "192.168.1.20", port: 5500)
        let rows = ConnectList.rows(
            servers: [livingRoom],
            paired: [livingRoom: true],
            progress: ConnectProgressTarget(
                endpoint: Endpoint(host: "192.168.1.20", port: 5501),
                name: nil,
                stage: .connecting))

        #expect(rows.count == 2)
        #expect(rows[0].isTemporary == true)
        #expect(rows[0].name == "192.168.1.20")
        #expect(rows[0].port == 5501)
        #expect(rows[0].stage == .connecting)
        #expect(rows[1].name == "living-room")
        #expect(rows[1].port == 5500)
        #expect(rows[1].stage == .idle)
    }

    @Test func prependsTemporaryRowWhenUnlistedAndMergesOnceDiscovered() {
        let progress = ConnectProgressTarget(
            endpoint: Endpoint(host: "192.168.1.20", port: 5500),
            name: "living-room",
            stage: .pairing)

        // Before discovery finds it: temporary row replaces empty state.
        let beforeDiscovery = ConnectList.rows(servers: [], paired: [:], progress: progress)
        #expect(beforeDiscovery.count == 1)
        #expect(beforeDiscovery[0].isTemporary == true)
        #expect(beforeDiscovery[0].name == "living-room")
        #expect(beforeDiscovery[0].stage == .pairing)

        // Once discovery finds the same endpoint: single row, no duplicate.
        let discovered = DiscoveredServer(name: "Living Room", host: "192.168.1.20", port: 5500)
        let afterDiscovery = ConnectList.rows(servers: [discovered], paired: [discovered: false], progress: progress)
        #expect(afterDiscovery.count == 1)
        #expect(afterDiscovery[0].isTemporary == false)
        #expect(afterDiscovery[0].name == "Living Room")
        #expect(afterDiscovery[0].stage == .pairing)

        // Once connecting ends: temporary row is gone.
        let ended = ConnectList.rows(servers: [], paired: [:], progress: nil)
        #expect(ended.isEmpty)
    }

    @Test func unlistedProgressFallsBackToAddressWhenNameIsMissing() {
        let rows = ConnectList.rows(
            servers: [],
            paired: [:],
            progress: ConnectProgressTarget(
                endpoint: Endpoint(host: " 10.0.0.5 ", port: 5500),
                name: "",
                stage: .downloadingData))

        #expect(rows.count == 1)
        #expect(rows[0].name == "10.0.0.5")
        #expect(rows[0].host == "10.0.0.5")
        #expect(rows[0].stage == .downloadingData)
    }

    // MARK: - Used before filtering

    @Test func prefilledAddressDoesNotHideItselfBeforeEditing() {
        let known = ["192.168.1.20", "192.168.1.21", "10.0.0.5"]
        #expect(ConnectList.usedBefore(knownHosts: known, typed: "192.168.1.20", edited: false) == known)
    }

    @Test func filtersAsYouTypeAndHidesExactMatchAfterEditing() {
        let known = ["192.168.1.20", "192.168.1.21", "10.0.0.5", "a", "b", "c"]
        #expect(ConnectList.usedBefore(knownHosts: known, typed: "192.168", edited: true) == ["192.168.1.20", "192.168.1.21"])
        #expect(ConnectList.usedBefore(knownHosts: known, typed: "192.168.1.20", edited: true).isEmpty)
        #expect(ConnectList.usedBefore(knownHosts: known, typed: "", edited: true).count == 5)
    }
}
