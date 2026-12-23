import Foundation
import Testing
@testable import ClementineKit

@MainActor
struct LibraryCoversTests {
    @MainActor
    final class Sent {
        var requests: [Pb_Remote_RequestCovers] = []
    }

    let sent = Sent()
    let folder = URL.temporaryDirectory.appending(path: "covers-\(UUID())")

    private func makeCovers() -> LibraryCovers {
        let sent = sent
        return LibraryCovers(folder: folder, delay: .milliseconds(10)) { sent.requests.append($0.requestCovers) }
    }

    private static func info(covers: Bool = true, serverID: String = "server") -> RemoteMessage {
        RemoteMessage(.info) {
            $0.responseClementineInfo.features = covers ? [.browse, .covers] : [.browse]
            $0.responseClementineInfo.serverID = serverID
        }
    }

    private static func cover(
        _ songURL: String, _ status: Pb_Remote_ResponseCover.Status = .ok, hash: String = "h1", data: String = ""
    ) -> RemoteMessage {
        RemoteMessage(.cover) {
            $0.responseCover.songURL = songURL
            $0.responseCover.status = status
            $0.responseCover.hash = hash
            $0.responseCover.data = Data(data.utf8)
        }
    }

    private func waitForRequests(_ count: Int) async throws {
        for _ in 0..<500 where sent.requests.count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(sent.requests.count == count)
    }

    /// All a cover's images, once there won't be any more.
    private func all(_ stream: AsyncStream<Data>) async -> [String] {
        var images: [String] = []
        for await data in stream {
            images.append(String(decoding: data, as: UTF8.self))
        }
        return images
    }

    @Test func asksForAScreenOfCoversTogether() async throws {
        let covers = makeCovers()
        covers.handle(Self.info())
        let first = covers.covers(of: "a", ahead: ["b", "c"])
        let second = covers.covers(of: "b", ahead: ["c", "d"])
        try await waitForRequests(1)
        // Those on screen first, each once.
        #expect(sent.requests[0].items.map(\.songURL) == ["a", "b", "c", "d"])
        #expect(sent.requests[0].items.allSatisfy { !$0.hasKnownHash })
        #expect(sent.requests[0].maxSize == 144)

        covers.handle(Self.cover("b", data: "B"))
        covers.handle(Self.cover("a", .noCover))
        #expect(await all(second) == ["B"])
        #expect(await all(first) == [])
    }

    @Test func showsTheCoverKeptWhileAskingIfItHasChanged() async throws {
        let covers = makeCovers()
        covers.handle(Self.info())
        let first = covers.covers(of: "a")
        try await waitForRequests(1)
        covers.handle(Self.cover("a", hash: "h1", data: "old"))
        #expect(await all(first) == ["old"])

        // It isn't asked for again on this connection.
        #expect(await all(covers.covers(of: "a")) == ["old"])
        try await Task.sleep(for: .milliseconds(50))
        #expect(sent.requests.count == 1)

        // Another time.
        let later = makeCovers()
        later.handle(Self.info())
        let unchanged = later.covers(of: "a")
        try await waitForRequests(2)
        #expect(sent.requests[1].items[0].knownHash == "h1")
        later.handle(Self.cover("a", .notModified))
        #expect(await all(unchanged) == ["old"])

        later.handle(Self.info())
        let changed = later.covers(of: "a")
        try await waitForRequests(3)
        later.handle(Self.cover("a", hash: "h2", data: "new"))
        #expect(await all(changed) == ["old", "new"])

        later.handle(Self.info())
        let removed = later.covers(of: "a")
        try await waitForRequests(4)
        #expect(sent.requests[3].items[0].knownHash == "h2")
        later.handle(Self.cover("a", .noCover))
        _ = await all(removed)
        for _ in 0..<100 where await !all(later.covers(of: "a")).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await all(later.covers(of: "a")) == [])
    }

    @Test func dropsCoversScrolledPast() async throws {
        let covers = makeCovers()
        covers.handle(Self.info())
        let gone = Task { await all(covers.covers(of: "a")) }
        let kept = covers.covers(of: "b")
        try await waitForRequests(1)
        gone.cancel()
        try await waitForRequests(2)
        #expect(sent.requests[1].items.map(\.songURL) == ["b"])

        let rest = Task { await all(kept) }
        rest.cancel()
        try await waitForRequests(3)
        #expect(sent.requests[2].items.isEmpty)
    }

    @Test func asksAgainOnANewConnection() async throws {
        let covers = makeCovers()
        // On screen before Clementine says what it can do.
        let stream = covers.covers(of: "a")
        try await Task.sleep(for: .milliseconds(50))
        #expect(sent.requests.isEmpty)
        covers.handle(Self.info())
        try await waitForRequests(1)
        covers.handle(Self.info())
        try await waitForRequests(2)
        #expect(sent.requests[1].items.map(\.songURL) == ["a"])
        covers.handle(Self.cover("a", data: "A"))
        #expect(await all(stream) == ["A"])
    }

    @Test func doesntAskAnOlderClementine() async throws {
        let covers = makeCovers()
        covers.handle(Self.info(covers: false))
        let stream = covers.covers(of: "a")
        try await Task.sleep(for: .milliseconds(50))
        #expect(sent.requests.isEmpty)
        _ = stream
    }

    @Test func keepsEachClementinesCoversApart() async throws {
        let covers = makeCovers()
        covers.handle(Self.info(serverID: "one"))
        let first = covers.covers(of: "a")
        try await waitForRequests(1)
        covers.handle(Self.cover("a", data: "A"))
        #expect(await all(first) == ["A"])

        covers.handle(Self.info(serverID: "two"))
        let second = covers.covers(of: "a")
        try await waitForRequests(2)
        #expect(!sent.requests[1].items[0].hasKnownHash)
        _ = second
    }

    @Test func forgetsTheCoversUsedLeastRecently() async throws {
        let cache = CoverCache(folder: folder, limit: 5000)
        for name in ["a", "b", "c"] {
            await cache.store(.init(hash: name, data: Data(count: 1300)), of: name, serverID: "s")
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await cache.cover(of: "a", serverID: "s")?.hash == "a")
        try await Task.sleep(for: .milliseconds(20))
        await cache.store(.init(hash: "d", data: Data(count: 1300)), of: "d", serverID: "s")
        #expect(await cache.cover(of: "b", serverID: "s") == nil)
        #expect(await cache.cover(of: "a", serverID: "s") != nil)
        #expect(await cache.cover(of: "d", serverID: "s") != nil)
    }
}
