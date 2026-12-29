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
        listener.service = NWListener.Service(name: name, type: ServiceBrowser.serviceType)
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
    }

    @Test func recognisesARefusedLocalNetworkPermission() {
        #expect(ServiceBrowser.isLocalNetworkDenied(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        #expect(!ServiceBrowser.isLocalNetworkDenied(.dns(DNSServiceErrorType(kDNSServiceErr_DefunctConnection))))
        #expect(!ServiceBrowser.isLocalNetworkDenied(.posix(.ENETDOWN)))
    }
}
