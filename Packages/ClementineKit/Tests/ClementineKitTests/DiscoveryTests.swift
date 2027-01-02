import dnssd
import Foundation
import Network
import Testing
@testable import ClementineKit

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DiscoveryTests {

    @Test func findsAClementineThatAnnouncesItself() async throws {
        let name = "Test Clementine \(UUID().uuidString.prefix(8))"
        // IPv4 only: a listener for both families binds [::], which fails on a host with no IPv6 at
        // all (such as a Linux container running the simulator under x86Sim), and is then never
        // announced. The test checks for an IPv4 address anyway.
        let parameters = NWParameters.tcp
        (parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let listener = try NWListener(using: parameters, on: .any)
        let tag = RemoteKeys.zeroconfTag(serverID: "zem")
        listener.service = NWListener.Service(
            name: name, type: ServiceBrowser.serviceType, txtRecord: NWTXTRecord([ServiceBrowser.serverIDTagKey: tag]))
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: .main)
        defer { listener.cancel() }

        let browser = ServiceBrowser()
        browser.start()
        defer { browser.stop() }
        try await eventually(timeout: .seconds(20)) {
            browser.servers.contains { $0.name == name }
        }
        let server = try #require(browser.servers.first { $0.name == name })
        #expect(server.port == listener.port?.rawValue)
        #expect(IPv4Address(server.host) != nil)
        #expect(server.tag == tag)
    }

    @Test func recognisesARefusedLocalNetworkPermission() {
        #expect(ServiceBrowser.isLocalNetworkDenied(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        #expect(!ServiceBrowser.isLocalNetworkDenied(.dns(DNSServiceErrorType(kDNSServiceErr_DefunctConnection))))
        #expect(!ServiceBrowser.isLocalNetworkDenied(.posix(.ENETDOWN)))
    }

    @Test func aPairedClementineIsKnownByItsTagWhateverItsCalled() {
        let zem = RemoteKeys.zeroconfTag(serverID: "zem")
        #expect(AutoConnectTarget(name: nil, serverID: "zem").matches(DiscoveredServer(name: "zem", host: "192.0.2.9", port: 5500, tag: zem)))
        #expect(AutoConnectTarget(name: "zem", serverID: "zem").matches(DiscoveredServer(name: "renamed", host: "192.0.2.9", port: 5500, tag: zem)))
    }

    @Test func anotherTagIsAnotherClementineEvenWithTheSameName() {
        let marvin = RemoteKeys.zeroconfTag(serverID: "marvin")
        #expect(!AutoConnectTarget(name: "zem", serverID: "zem").matches(DiscoveredServer(name: "zem", host: "192.0.2.9", port: 5500, tag: marvin)))
    }

    @Test func aClementineWithoutATagIsKnownByItsName() {
        let target = AutoConnectTarget(name: "zem", serverID: "zem")
        #expect(target.matches(DiscoveredServer(name: "zem", host: "192.0.2.9", port: 5500)))
        #expect(!target.matches(DiscoveredServer(name: "marvin", host: "192.0.2.9", port: 5500)))
        #expect(!AutoConnectTarget(name: nil, serverID: "zem").matches(DiscoveredServer(name: "zem", host: "192.0.2.9", port: 5500)))
    }

    @Test func anUnpairedClementineIsKnownByItsName() {
        let zem = RemoteKeys.zeroconfTag(serverID: "zem")
        let target = AutoConnectTarget(name: "zem", serverID: nil)
        #expect(target.matches(DiscoveredServer(name: "zem", host: "192.0.2.9", port: 5500, tag: zem)))
        #expect(!target.matches(DiscoveredServer(name: "marvin", host: "192.0.2.9", port: 5500, tag: zem)))
    }

    @Test func notAtTheAddressItWasLostAt() {
        let zem = RemoteKeys.zeroconfTag(serverID: "zem")
        let target = AutoConnectTarget(name: nil, serverID: "zem", notAt: Endpoint(host: "192.0.2.5", port: 5500))
        #expect(!target.matches(DiscoveredServer(name: "zem", host: "192.0.2.5", port: 5500, tag: zem)))
        #expect(target.matches(DiscoveredServer(name: "zem", host: "192.0.2.5", port: 5501, tag: zem)))
        #expect(target.matches(DiscoveredServer(name: "zem", host: "192.0.2.9", port: 5500, tag: zem)))
    }
}
