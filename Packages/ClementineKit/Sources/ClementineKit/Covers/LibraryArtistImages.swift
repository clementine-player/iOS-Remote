import Foundation
import Observation

/// The images of artists in Clementine's library, asked for as they come on screen and gently
/// filled in the background when visible requests are idle.
///
/// Each request to Clementine replaces the one before, so visible artist rows (plus lookahead)
/// always preempt background trickle-fetching, and artists scrolled past are never sent. Images
/// are kept in a 20 MB LRU disk cache keyed by server, size and normalized artist name, and shown
/// immediately while Clementine checks whether they've changed, once per connection.
@MainActor
@Observable
public final class LibraryArtistImages {
    /// The longest edge asked for, in pixels: crisp for 40 pt rows and 56 pt artist headers at 3x,
    /// matching Clementine's default.
    public nonisolated static let maxSize = 200
    /// The most artists Clementine takes in one request.
    public nonisolated static let maxItems = 100
    /// How many upcoming artists after a visible row to prefetch alongside it.
    public nonisolated static let lookaheadCount = 10
    /// How many uncached artists to fetch per background trickle batch.
    public nonisolated static let defaultBackgroundBatchSize = 4
    /// Maximum accepted JPEG payload size (1 MB); larger or empty `.ok` responses are ignored as no image.
    public nonisolated static let maxImageBytes = 1_048_576

    /// Incremented on each Clementine INFO message so visible rows revalidate on reconnect or
    /// clear when switching to a server without artist images.
    public private(set) var connectionID = 0

    /// Whether the connected Clementine supports artist images.
    public var isSupported: Bool {
        serverID != nil
    }

    private struct Candidate {
        var name: String
        var key: String
    }

    private struct Wanted {
        var artist: String
        var key: String
        /// Artists likely to scroll into view next.
        var ahead: [Candidate]
        var images: AsyncStream<Data?>.Continuation
        var isShown = false
    }

    private enum RequestMode {
        case none, visible, background
    }

    @ObservationIgnored private let cache: CoverCache
    @ObservationIgnored private let memoryCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 250
        cache.totalCostLimit = 6_000_000
        return cache
    }()
    @ObservationIgnored private let delay: Duration
    @ObservationIgnored private let backgroundDelay: Duration
    @ObservationIgnored private let backgroundBatchSize: Int
    @ObservationIgnored private let requestTimeout: Duration
    @ObservationIgnored private let send: @MainActor (RemoteMessage) -> Void

    /// The server id of the Clementine connected, if it sends artist images.
    @ObservationIgnored private var serverID: String?
    /// Whether the connection is currently open to send requests.
    @ObservationIgnored private var isConnected = false
    @ObservationIgnored private var wanted: [UUID: Wanted] = [:]
    /// The keys of [wanted], the first asked for first.
    @ObservationIgnored private var order: [UUID] = []
    /// Normalized artist keys in the last request that Clementine hasn't answered for.
    @ObservationIgnored private var requested: Set<String> = []
    @ObservationIgnored private var requestMode: RequestMode = .none
    /// Normalized artist keys Clementine has answered for on this connection.
    @ObservationIgnored private var answered: Set<String> = []
    /// Normalized artist keys already verified on disk during background scan on this connection.
    @ObservationIgnored private var checkedCached: Set<String> = []
    /// Background artists whose batch timed out without an answer on this connection, so
    /// background fill moves on instead of looping on a dropped item (visible rows can still ask).
    @ObservationIgnored private var skippedBackground: Set<String> = []
    /// All library artists eligible for low-priority background fill.
    @ObservationIgnored private var backgroundArtists: [Candidate] = []
    @ObservationIgnored private var backgroundKeys: Set<String> = []
    @ObservationIgnored private var needsRequest = false
    @ObservationIgnored private var requesting: Task<Void, Never>?
    @ObservationIgnored private var requestGeneration = 0
    @ObservationIgnored private var backgroundTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundGeneration = 0
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?
    @ObservationIgnored private var watchdogGeneration = 0

    /// Keeps artist images in [folder], and asks Clementine for them with [send].
    /// Visible row changes are coalesced over [delay]; when visible requests are idle, uncached
    /// background artists are trickle-fetched in batches of [backgroundBatchSize], spaced by
    /// [backgroundDelay]. Stalled requests time out after [requestTimeout] so background fill
    /// cannot hang indefinitely.
    public init(
        folder: URL,
        delay: Duration = .milliseconds(150),
        backgroundDelay: Duration = .milliseconds(500),
        backgroundBatchSize: Int = defaultBackgroundBatchSize,
        requestTimeout: Duration = .seconds(30),
        cacheLimit: Int = 20_000_000,
        send: @escaping @MainActor (RemoteMessage) -> Void
    ) {
        cache = CoverCache(folder: folder, limit: cacheLimit)
        self.delay = delay
        self.backgroundDelay = backgroundDelay
        self.backgroundBatchSize = max(1, min(backgroundBatchSize, Self.maxItems))
        self.requestTimeout = requestTimeout
        self.send = send
    }

    /// Normalizes an artist name for cache keying and deduplication.
    public nonisolated static func normalize(_ artist: String) -> String {
        artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Whether [artist] is a real artist name we can request an image for (not empty, whitespace,
    /// or Clementine's synthetic Various artists marker).
    public nonisolated static func isEligible(_ artist: String) -> Bool {
        artist != BrowseItem.variousArtists && !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Synchronously returns in-memory cached image data for [artist] on the active server, if any,
    /// so scrolling back over already-loaded rows renders without flicker.
    public func cachedData(of artist: String) -> Data? {
        guard let serverID, Self.isEligible(artist) else { return nil }
        return memoryCache.object(forKey: memKey(Self.normalize(artist), serverID: serverID)) as Data?
    }

    /// The image of [artist] while it's on screen: the kept image if any, then Clementine's if
    /// changed, or `nil` if a previously shown cached image is gone (`STATUS_NO_IMAGE`). Yields
    /// nothing for empty names, Various artists, or older servers without artist image support.
    /// Artists in [ahead] are prefetched alongside it at high priority.
    public func images(of artist: String, ahead: [String] = []) -> AsyncStream<Data?> {
        guard Self.isEligible(artist) else {
            return AsyncStream { $0.finish() }
        }
        let key = Self.normalize(artist)
        var eligibleAhead: [Candidate] = []
        var seenAhead: Set<String> = [key]
        for next in ahead where Self.isEligible(next) {
            let nextKey = Self.normalize(next)
            if seenAhead.insert(nextKey).inserted {
                eligibleAhead.append(Candidate(name: next, key: nextKey))
            }
        }

        let (stream, continuation) = AsyncStream.makeStream(of: Data?.self)
        let id = UUID()
        wanted[id] = Wanted(artist: artist, key: key, ahead: eligibleAhead, images: continuation)
        order.append(id)
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.stop(id) }
        }

        if let serverID, let data = memoryCache.object(forKey: memKey(key, serverID: serverID)) as Data? {
            show(data, id)
            if answered.contains(key) {
                continuation.finish()
            }
        } else {
            Task {
                await showKept(id)
                if answered.contains(key) {
                    continuation.finish()
                }
            }
        }
        request()
        return stream
    }

    /// Sets the full list of library artists to trickle-fetch in the background when visible
    /// requests are idle. Empty names and Various artists are skipped.
    public func setBackgroundArtists(_ artists: [String]) {
        var deduped: [Candidate] = []
        var seen: Set<String> = []
        for artist in artists where Self.isEligible(artist) {
            let key = Self.normalize(artist)
            if seen.insert(key).inserted {
                deduped.append(Candidate(name: artist, key: key))
            }
        }
        backgroundArtists = deduped
        backgroundKeys = seen
        if backgroundArtists.isEmpty {
            cancelBackground()
        } else {
            scheduleBackgroundIfIdle()
        }
    }

    /// Pauses all outgoing requests and background fill when the connection drops or suspends.
    public func disconnected() {
        isConnected = false
        cancelBackground()
        cancelWatchdog()
        requestGeneration += 1
        requesting?.cancel()
        requesting = nil
        needsRequest = false
        requested = []
        requestMode = .none
    }

    /// Takes Clementine's messages.
    public func handle(_ message: RemoteMessage) {
        switch message.type {
        case .info:
            // A new connection: what the last one was asked for won't come.
            let info = message.responseClementineInfo
            let newServerID = info.features.contains(.artistImages) && !info.serverID.isEmpty ? info.serverID : nil
            if newServerID != serverID {
                memoryCache.removeAllObjects()
            }
            serverID = newServerID
            isConnected = newServerID != nil
            requested = []
            requestMode = .none
            answered = []
            checkedCached = []
            skippedBackground = []
            cancelBackground()
            cancelWatchdog()
            connectionID += 1
            if !order.isEmpty {
                request()
            } else {
                scheduleBackgroundIfIdle()
            }
        case .artistImage:
            guard let serverID else { return }
            let response = message.responseArtistImage
            guard Self.isEligible(response.artist) else { return }
            let key = Self.normalize(response.artist)
            let isExpected = requested.contains(key)
                || order.contains(where: { wanted[$0]?.key == key })
                || backgroundKeys.contains(key)
            guard isExpected else { return }
            requested.remove(key)
            if requested.isEmpty {
                requestMode = .none
                cancelWatchdog()
            }
            answered.insert(key)
            Task { await take(response, key: key, serverID: serverID) }
            if requested.isEmpty {
                scheduleBackgroundIfIdle()
            }
        default:
            break
        }
    }

    private func diskKey(_ normalizedArtist: String) -> String {
        "\(Self.maxSize)\n\(normalizedArtist)"
    }

    private func memKey(_ normalizedArtist: String, serverID: String) -> NSString {
        "\(serverID)\n\(Self.maxSize)\n\(normalizedArtist)" as NSString
    }

    private func take(_ response: Pb_Remote_ResponseArtistImage, key: String, serverID: String) async {
        let ids = order.filter { wanted[$0]?.key == key }
        switch response.status {
        case .ok where !response.data.isEmpty && response.data.count <= Self.maxImageBytes:
            if serverID == self.serverID {
                memoryCache.setObject(response.data as NSData, forKey: memKey(key, serverID: serverID), cost: response.data.count)
            }
            for id in ids {
                show(response.data, id)
            }
            await cache.store(.init(hash: response.hash, data: response.data), of: diskKey(key), serverID: serverID)
            for id in ids {
                wanted[id]?.images.finish()
            }
        case .notModified:
            // Verify the cached entry wasn't evicted between sending known_hash and receiving
            // NOT_MODIFIED; if it's gone, drop it from answered and re-request without known_hash.
            let kept = await cache.cover(of: diskKey(key), serverID: serverID)
            guard serverID == self.serverID else { return }
            if let kept {
                memoryCache.setObject(kept.data as NSData, forKey: memKey(key, serverID: serverID), cost: kept.data.count)
                for id in ids where wanted[id]?.isShown == false {
                    show(kept.data, id)
                }
                for id in ids {
                    wanted[id]?.images.finish()
                }
            } else {
                memoryCache.removeObject(forKey: memKey(key, serverID: serverID))
                answered.remove(key)
                checkedCached.remove(key)
                if order.contains(where: { wanted[$0]?.key == key }) {
                    request()
                } else {
                    scheduleBackgroundIfIdle()
                }
            }
        default:
            if serverID == self.serverID {
                memoryCache.removeObject(forKey: memKey(key, serverID: serverID))
            }
            for id in ids {
                if wanted[id]?.isShown == true {
                    wanted[id]?.images.yield(nil)
                }
                wanted[id]?.isShown = true
            }
            await cache.remove(diskKey(key), serverID: serverID)
            for id in ids {
                wanted[id]?.images.finish()
            }
        }
    }

    private func show(_ data: Data, _ id: UUID) {
        wanted[id]?.isShown = true
        wanted[id]?.images.yield(data)
    }

    /// Shows the image kept on disk for [id], unless it already has one.
    private func showKept(_ id: UUID) async {
        guard let serverID, let key = wanted[id]?.key,
            let kept = await cache.cover(of: diskKey(key), serverID: serverID),
            wanted[id]?.isShown == false,
            serverID == self.serverID
        else { return }
        memoryCache.setObject(kept.data as NSData, forKey: memKey(key, serverID: serverID), cost: kept.data.count)
        show(kept.data, id)
    }

    private func stop(_ id: UUID) {
        guard wanted.removeValue(forKey: id) != nil else { return }
        order.removeAll { $0 == id }
        request()
    }

    private func cancelBackground() {
        backgroundGeneration += 1
        backgroundTask?.cancel()
        backgroundTask = nil
    }

    private func cancelWatchdog() {
        watchdogGeneration += 1
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    private func armWatchdog() {
        cancelWatchdog()
        let generation = watchdogGeneration
        watchdogTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: requestTimeout)
            guard !Task.isCancelled, generation == watchdogGeneration else { return }
            watchdogTask = nil
            guard !requested.isEmpty else { return }
            if requestMode == .background {
                skippedBackground.formUnion(requested)
            }
            requested = []
            requestMode = .none
            scheduleBackgroundIfIdle()
        }
    }

    /// Asks Clementine for what's visible, soon, immediately pausing any background trickle.
    private func request() {
        cancelBackground()
        needsRequest = true
        guard requesting == nil else { return }
        requestGeneration += 1
        let generation = requestGeneration
        requesting = Task {
            while needsRequest {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, generation == requestGeneration else { return }
                needsRequest = false
                await sendVisibleRequest()
            }
            guard !Task.isCancelled, generation == requestGeneration else { return }
            requesting = nil
            if requested.isEmpty {
                scheduleBackgroundIfIdle()
            }
        }
    }

    private func sendVisibleRequest() async {
        guard isConnected, let serverID else { return }
        let onScreen = order.compactMap { wanted[$0] }
        var targets: [Candidate] = []
        var seen: Set<String> = []
        for candidate in onScreen.map({ Candidate(name: $0.artist, key: $0.key) }) + onScreen.flatMap(\.ahead) {
            guard !answered.contains(candidate.key), seen.insert(candidate.key).inserted else { continue }
            targets.append(candidate)
            if targets.count == Self.maxItems { break }
        }

        if targets.isEmpty {
            if requestMode == .visible && !requested.isEmpty {
                requested = []
                requestMode = .none
                cancelWatchdog()
                send(Messages.requestArtistImages([], maxSize: Self.maxSize))
            }
            return
        }

        let targetKeys = Set(targets.map(\.key))
        // Nothing new, and nothing to drop.
        guard requestMode != .visible || targetKeys != requested else { return }

        var items: [Pb_Remote_RequestArtistImages.Item] = []
        for target in targets {
            var item = Pb_Remote_RequestArtistImages.Item()
            item.artist = target.name
            if let kept = await cache.cover(of: diskKey(target.key), serverID: serverID) {
                item.knownHash = kept.hash
            }
            items.append(item)
        }
        // Connected to another or disconnected since.
        guard isConnected, serverID == self.serverID else { return }
        // Some may have been answered meanwhile.
        items.removeAll { answered.contains(Self.normalize($0.artist)) }
        if items.isEmpty {
            if requestMode == .visible && !requested.isEmpty {
                requested = []
                requestMode = .none
                cancelWatchdog()
                send(Messages.requestArtistImages([], maxSize: Self.maxSize))
            }
            return
        }
        requested = Set(items.map { Self.normalize($0.artist) })
        requestMode = .visible
        armWatchdog()
        send(Messages.requestArtistImages(items, maxSize: Self.maxSize))
    }

    /// Gently trickle-fetches remaining uncached library artists once visible requests are idle.
    private func scheduleBackgroundIfIdle() {
        guard isConnected, serverID != nil, !backgroundArtists.isEmpty,
            requesting == nil, !needsRequest, requested.isEmpty, backgroundTask == nil
        else { return }
        backgroundGeneration += 1
        let generation = backgroundGeneration
        backgroundTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: backgroundDelay)
            guard !Task.isCancelled, generation == backgroundGeneration else { return }
            await sendBackgroundBatch(generation: generation)
        }
    }

    private func sendBackgroundBatch(generation: Int) async {
        guard isConnected, let serverID, requesting == nil, !needsRequest, requested.isEmpty,
            generation == backgroundGeneration
        else {
            if !Task.isCancelled, generation == backgroundGeneration { backgroundTask = nil }
            return
        }
        let visibleKeys = Set(order.compactMap { wanted[$0]?.key })
        var items: [Pb_Remote_RequestArtistImages.Item] = []
        for artist in backgroundArtists {
            guard !Task.isCancelled, generation == backgroundGeneration else { return }
            if answered.contains(artist.key) || checkedCached.contains(artist.key)
                || skippedBackground.contains(artist.key) || visibleKeys.contains(artist.key)
            {
                continue
            }
            if await cache.contains(diskKey(artist.key), serverID: serverID) {
                checkedCached.insert(artist.key)
                continue
            }
            guard !Task.isCancelled, generation == backgroundGeneration,
                isConnected, serverID == self.serverID,
                requesting == nil, !needsRequest, requested.isEmpty
            else {
                if !Task.isCancelled, generation == backgroundGeneration { backgroundTask = nil }
                return
            }
            if answered.contains(artist.key) || skippedBackground.contains(artist.key) { continue }
            var item = Pb_Remote_RequestArtistImages.Item()
            item.artist = artist.name
            items.append(item)
            if items.count == backgroundBatchSize { break }
        }
        guard !Task.isCancelled, generation == backgroundGeneration,
            isConnected, serverID == self.serverID,
            requesting == nil, !needsRequest, requested.isEmpty
        else {
            if !Task.isCancelled, generation == backgroundGeneration { backgroundTask = nil }
            return
        }
        items.removeAll { answered.contains(Self.normalize($0.artist)) || skippedBackground.contains(Self.normalize($0.artist)) }
        backgroundTask = nil
        guard !items.isEmpty else { return }
        requested = Set(items.map { Self.normalize($0.artist) })
        requestMode = .background
        armWatchdog()
        send(Messages.requestArtistImages(items, maxSize: Self.maxSize))
    }
}
