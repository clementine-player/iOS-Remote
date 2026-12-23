import Foundation

/// The covers of albums in Clementine's library, asked for as they come on screen.
///
/// Each request to Clementine replaces the one before, so it always has all the covers still
/// wanted, and those scrolled past are never sent. Covers are kept, and shown while Clementine
/// says whether they've changed, once per connection.
@MainActor
public final class LibraryCovers {
    /// The longest edge asked for, in pixels: enough for a header's 48 points.
    static let maxSize = 144
    /// The most covers Clementine takes in one request.
    static let maxItems = 100

    private struct Wanted {
        var songURL: String
        /// Songs whose covers are likely to be wanted next.
        var ahead: [String]
        var covers: AsyncStream<Data>.Continuation
        var isShown = false
    }

    private let cache: CoverCache
    private let delay: Duration
    private let send: @MainActor (RemoteMessage) -> Void

    /// The server id of the Clementine connected, if it sends covers.
    private var serverID: String?
    private var wanted: [UUID: Wanted] = [:]
    /// The keys of [wanted], the first asked for first.
    private var order: [UUID] = []
    /// The songs in the last request that Clementine hasn't answered for.
    private var requested: Set<String> = []
    /// The songs it has answered for on this connection.
    private var answered: Set<String> = []
    private var needsRequest = false
    private var requesting: Task<Void, Never>?

    /// Keeps covers in [folder], and asks Clementine for them with [send], [delay] after they're
    /// wanted so that those of a whole screen are asked for together.
    public init(folder: URL, delay: Duration = .milliseconds(150), send: @escaping @MainActor (RemoteMessage) -> Void) {
        cache = CoverCache(folder: folder)
        self.delay = delay
        self.send = send
    }

    /// The cover of the library's song [songURL] while it's on screen: the one kept, if any, then
    /// Clementine's if that's different. There are none if it has no cover, or this Clementine
    /// can't send them. The covers of the songs [ahead] are fetched too, to be there when they're
    /// scrolled to.
    public func covers(of songURL: String, ahead: [String] = []) -> AsyncStream<Data> {
        let (stream, covers) = AsyncStream.makeStream(of: Data.self)
        let id = UUID()
        wanted[id] = Wanted(songURL: songURL, ahead: ahead, covers: covers)
        order.append(id)
        covers.onTermination = { [weak self] _ in
            Task { @MainActor in self?.stop(id) }
        }
        Task {
            await showKept(id)
            if answered.contains(songURL) {
                covers.finish()
            }
        }
        request()
        return stream
    }

    /// Takes Clementine's messages.
    public func handle(_ message: RemoteMessage) {
        switch message.type {
        case .info:
            // A new connection: what the last one was asked for won't come.
            let info = message.responseClementineInfo
            serverID = info.features.contains(.covers) && !info.serverID.isEmpty ? info.serverID : nil
            requested = []
            answered = []
            request()
        case .cover:
            guard let serverID else { return }
            let response = message.responseCover
            requested.remove(response.songURL)
            answered.insert(response.songURL)
            Task { await take(response, serverID: serverID) }
        default:
            break
        }
    }

    private func take(_ response: Pb_Remote_ResponseCover, serverID: String) async {
        let ids = order.filter { wanted[$0]?.songURL == response.songURL }
        switch response.status {
        case .ok:
            for id in ids {
                show(response.data, id)
            }
            await cache.store(.init(hash: response.hash, data: response.data), of: response.songURL, serverID: serverID)
        case .notModified:
            for id in ids {
                await showKept(id)
            }
        default:
            await cache.remove(response.songURL, serverID: serverID)
        }
        for id in ids {
            wanted[id]?.covers.finish()
        }
    }

    private func show(_ data: Data, _ id: UUID) {
        wanted[id]?.isShown = true
        wanted[id]?.covers.yield(data)
    }

    /// Shows the cover kept for [id], unless it has one.
    private func showKept(_ id: UUID) async {
        guard let serverID, let songURL = wanted[id]?.songURL,
            let cover = await cache.cover(of: songURL, serverID: serverID),
            wanted[id]?.isShown == false
        else { return }
        show(cover.data, id)
    }

    private func stop(_ id: UUID) {
        wanted[id] = nil
        order.removeAll { $0 == id }
        request()
    }

    /// Asks Clementine for what's wanted, soon.
    private func request() {
        needsRequest = true
        guard requesting == nil else { return }
        requesting = Task {
            while needsRequest {
                try? await Task.sleep(for: delay)
                needsRequest = false
                await sendRequest()
            }
            requesting = nil
        }
    }

    private func sendRequest() async {
        guard let serverID else { return }
        let onScreen = order.compactMap { wanted[$0] }
        var songURLs: [String] = []
        for songURL in onScreen.map(\.songURL) + onScreen.flatMap(\.ahead)
        where !answered.contains(songURL) && !songURLs.contains(songURL) {
            songURLs.append(songURL)
        }
        songURLs = Array(songURLs.prefix(Self.maxItems))
        // Nothing new, and nothing to drop.
        guard Set(songURLs) != requested else { return }

        var items: [Pb_Remote_RequestCovers.Item] = []
        for songURL in songURLs {
            var item = Pb_Remote_RequestCovers.Item()
            item.songURL = songURL
            if let cover = await cache.cover(of: songURL, serverID: serverID) {
                item.knownHash = cover.hash
            }
            items.append(item)
        }
        // Connected to another since.
        guard serverID == self.serverID else { return }
        // Some may have been answered meanwhile.
        items.removeAll { answered.contains($0.songURL) }
        requested = Set(items.map(\.songURL))
        send(Messages.requestCovers(items, maxSize: Self.maxSize))
    }
}
