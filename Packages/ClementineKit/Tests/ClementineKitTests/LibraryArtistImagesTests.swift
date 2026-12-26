import Foundation
import Testing
@testable import ClementineKit

@MainActor
struct LibraryArtistImagesTests {
    @MainActor
    final class Sent {
        var requests: [Pb_Remote_RequestArtistImages] = []
    }

    let sent = Sent()
    let folder = URL.temporaryDirectory.appending(path: "artist-images-\(UUID())")

    private func makeImages(
        delay: Duration = .milliseconds(10),
        backgroundDelay: Duration = .milliseconds(25),
        backgroundBatchSize: Int = 4,
        requestTimeout: Duration = .seconds(30)
    ) -> LibraryArtistImages {
        let sent = sent
        return LibraryArtistImages(
            folder: folder,
            delay: delay,
            backgroundDelay: backgroundDelay,
            backgroundBatchSize: backgroundBatchSize,
            requestTimeout: requestTimeout
        ) {
            sent.requests.append($0.requestArtistImages)
        }
    }

    private static func info(artistImages: Bool = true, serverID: String = "server") -> RemoteMessage {
        RemoteMessage(.info) {
            $0.responseClementineInfo.features = artistImages ? [.browse, .covers, .artistImages] : [.browse, .covers]
            $0.responseClementineInfo.serverID = serverID
        }
    }

    private static func artistImage(
        _ artist: String, _ status: Pb_Remote_ResponseArtistImage.Status = .ok, hash: String = "h1", data: String = ""
    ) -> RemoteMessage {
        RemoteMessage(.artistImage) {
            $0.responseArtistImage.artist = artist
            $0.responseArtistImage.status = status
            $0.responseArtistImage.hash = hash
            $0.responseArtistImage.data = Data(data.utf8)
        }
    }

    private func waitForRequests(_ count: Int) async throws {
        for _ in 0..<500 where sent.requests.count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(sent.requests.count == count)
    }

    /// All updates emitted for an artist image stream, as UTF-8 strings (`nil` when cleared).
    private func all(_ stream: AsyncStream<Data?>) async -> [String?] {
        var updates: [String?] = []
        for await data in stream {
            updates.append(data.map { String(decoding: $0, as: UTF8.self) })
        }
        return updates
    }

    @Test func asksForVisibleArtistsAndLookaheadTogether() async throws {
        let images = makeImages()
        images.handle(Self.info())
        let first = images.images(of: "Chopin", ahead: ["Debussy", "Satie"])
        let second = images.images(of: "Debussy", ahead: ["Satie", "Ravel"])
        try await waitForRequests(1)

        // Visible rows first, then ahead, deduplicated.
        #expect(sent.requests[0].items.map(\.artist) == ["Chopin", "Debussy", "Satie", "Ravel"])
        #expect(sent.requests[0].items.allSatisfy { !$0.hasKnownHash })
        #expect(sent.requests[0].maxSize == LibraryArtistImages.maxSize)

        images.handle(Self.artistImage("Debussy", data: "IMG_DEBUSSY"))
        images.handle(Self.artistImage("Chopin", .noImage))
        #expect(await all(second) == ["IMG_DEBUSSY"])
        #expect(await all(first) == [])
    }

    @Test func revalidatesCachedImageWithKnownHashAndCleansUpOnNoImage() async throws {
        let images = makeImages()
        images.handle(Self.info())
        let first = images.images(of: "Radiohead")
        try await waitForRequests(1)
        images.handle(Self.artistImage("Radiohead", hash: "h1", data: "old"))
        #expect(await all(first) == ["old"])

        // Already answered on this connection: served from cache without another request.
        #expect(await all(images.images(of: "Radiohead")) == ["old"])
        try await Task.sleep(for: .milliseconds(50))
        #expect(sent.requests.count == 1)

        // Fresh instance (disk cache only): sends known_hash and keeps cached image on NOT_MODIFIED.
        let later = makeImages()
        later.handle(Self.info())
        let unchanged = later.images(of: "Radiohead")
        try await waitForRequests(2)
        #expect(sent.requests[1].items.map(\.artist) == ["Radiohead"])
        #expect(sent.requests[1].items[0].knownHash == "h1")
        later.handle(Self.artistImage("Radiohead", .notModified, hash: "h1"))
        #expect(await all(unchanged) == ["old"])

        // New connection with updated image: shows cached immediately, then updated image.
        later.handle(Self.info())
        let updated = later.images(of: "Radiohead")
        try await waitForRequests(3)
        #expect(sent.requests[2].items[0].knownHash == "h1")
        later.handle(Self.artistImage("Radiohead", .ok, hash: "h2", data: "new"))
        #expect(await all(updated) == ["old", "new"])

        // New connection where server removed the image: shows cached, then yields nil to fall back
        // to person.fill, and deletes stale entry from disk & memory cache.
        later.handle(Self.info())
        let removed = later.images(of: "Radiohead")
        try await waitForRequests(4)
        #expect(sent.requests[3].items[0].knownHash == "h2")
        later.handle(Self.artistImage("Radiohead", .noImage))
        #expect(await all(removed) == ["new", nil])
        #expect(later.cachedData(of: "Radiohead") == nil)
        #expect(await all(later.images(of: "Radiohead")) == [])

        // Another fresh instance also sees nothing on disk and sends no known_hash.
        let afterRemoval = makeImages()
        afterRemoval.handle(Self.info())
        let refetch = afterRemoval.images(of: "Radiohead")
        try await waitForRequests(5)
        #expect(!sent.requests[4].items[0].hasKnownHash)
        afterRemoval.handle(Self.artistImage("Radiohead", .noImage))
        #expect(await all(refetch) == [])
    }

    @Test func dropsArtistsScrolledPast() async throws {
        let images = makeImages()
        images.handle(Self.info())
        let goneStream = images.images(of: "A")
        let gone = Task { await all(goneStream) }
        let kept = images.images(of: "B")
        try await waitForRequests(1)
        #expect(sent.requests[0].items.map(\.artist) == ["A", "B"])

        gone.cancel()
        try await waitForRequests(2)
        #expect(sent.requests[1].items.map(\.artist) == ["B"])

        let rest = Task { await all(kept) }
        rest.cancel()
        try await waitForRequests(3)
        #expect(sent.requests[2].items.isEmpty)
    }

    @Test func skipsEmptyWhitespaceAndVariousArtists() async throws {
        let images = makeImages()
        images.handle(Self.info())

        #expect(await all(images.images(of: "")) == [])
        #expect(await all(images.images(of: "   \t\n")) == [])
        #expect(await all(images.images(of: BrowseItem.variousArtists)) == [])

        let stream = images.images(of: "Chopin", ahead: ["", "  ", BrowseItem.variousArtists, "Debussy"])
        try await waitForRequests(1)
        #expect(sent.requests[0].items.map(\.artist) == ["Chopin", "Debussy"])

        // Set while the visible request is unanswered, so background fill waits for it to finish
        // rather than racing it.
        images.setBackgroundArtists(["", "   ", BrowseItem.variousArtists, "Valid"])

        images.handle(Self.artistImage("Chopin", data: "C"))
        images.handle(Self.artistImage("Debussy", data: "D"))
        #expect(await all(stream) == ["C"])

        // Background fill should only ask for "Valid", skipping empty/whitespace/Various Artists.
        try await waitForRequests(2)
        #expect(sent.requests[1].items.map(\.artist) == ["Valid"])
    }

    @Test func normalizesArtistNamesForCacheAndDeduplication() async throws {
        let images = makeImages()
        images.handle(Self.info())
        let first = images.images(of: "Radiohead", ahead: ["  radiohead ", "RADIOHEAD"])
        try await waitForRequests(1)
        #expect(sent.requests[0].items.map(\.artist) == ["Radiohead"])
        images.handle(Self.artistImage("Radiohead", hash: "h1", data: "R"))
        #expect(await all(first) == ["R"])

        // Different casing/whitespace resolves to the same cached entry without re-requesting.
        #expect(await all(images.images(of: "  RADIOHEAD ")) == ["R"])
        try await Task.sleep(for: .milliseconds(40))
        #expect(sent.requests.count == 1)
    }

    @Test func backgroundFillTricklesUncachedArtistsInSmallBatchesWhenIdle() async throws {
        // Pre-populate disk cache for "CachedArtist".
        let seed = makeImages()
        seed.handle(Self.info())
        let seeded = seed.images(of: "CachedArtist")
        try await waitForRequests(1)
        seed.handle(Self.artistImage("CachedArtist", hash: "hc", data: "C"))
        #expect(await all(seeded) == ["C"])
        sent.requests.removeAll()

        // Fresh instance on the same disk cache folder.
        let images = makeImages(delay: .milliseconds(10), backgroundDelay: .milliseconds(25), backgroundBatchSize: 4)
        images.handle(Self.info())
        images.setBackgroundArtists(["Visible", "CachedArtist", "B1", "B2", "B3", "B4", "B5"])

        // Visible row takes priority and cancels background delay.
        let visible = images.images(of: "Visible")
        try await waitForRequests(1)
        #expect(sent.requests[0].items.map(\.artist) == ["Visible"])

        // While visible request is still in flight, no background batch is sent.
        try await Task.sleep(for: .milliseconds(60))
        #expect(sent.requests.count == 1)

        // Answer visible row -> becomes idle -> first background batch of 4 uncached artists.
        images.handle(Self.artistImage("Visible", data: "V"))
        #expect(await all(visible) == ["V"])
        try await waitForRequests(2)
        #expect(sent.requests[1].items.map(\.artist) == ["B1", "B2", "B3", "B4"])
        #expect(sent.requests[1].items.allSatisfy { !$0.hasKnownHash })

        // Does not burst next batch until current batch finishes.
        images.handle(Self.artistImage("B1", data: "1"))
        images.handle(Self.artistImage("B2", .noImage))
        images.handle(Self.artistImage("B3", data: "3"))
        try await Task.sleep(for: .milliseconds(60))
        #expect(sent.requests.count == 2)

        // Last answer of batch 1 arrives -> batch 2 sends remaining "B5" (skipping CachedArtist).
        images.handle(Self.artistImage("B4", data: "4"))
        try await waitForRequests(3)
        #expect(sent.requests[2].items.map(\.artist) == ["B5"])

        // Once B5 is answered, no more background requests are sent.
        images.handle(Self.artistImage("B5", data: "5"))
        try await Task.sleep(for: .milliseconds(60))
        #expect(sent.requests.count == 3)
    }

    @Test func scrollInterruptsBackgroundFillAndResumesDroppedArtists() async throws {
        let images = makeImages(delay: .milliseconds(10), backgroundDelay: .milliseconds(20), backgroundBatchSize: 4)
        images.handle(Self.info())
        images.setBackgroundArtists(["B1", "B2", "B3", "B4", "B5"])

        // Idle -> first background batch fires.
        try await waitForRequests(1)
        #expect(sent.requests[0].items.map(\.artist) == ["B1", "B2", "B3", "B4"])

        // Only B1 arrives before the user scrolls to V1 and V2.
        images.handle(Self.artistImage("B1", data: "1"))
        let v1 = images.images(of: "V1", ahead: ["V2"])
        try await waitForRequests(2)
        // High-priority visible request immediately replaces the in-flight background batch.
        #expect(sent.requests[1].items.map(\.artist) == ["V1", "V2"])

        // Answer visible artists -> background resumes with dropped B2, B3, B4 plus B5.
        images.handle(Self.artistImage("V1", data: "V1"))
        images.handle(Self.artistImage("V2", data: "V2"))
        #expect(await all(v1) == ["V1"])

        try await waitForRequests(3)
        #expect(sent.requests[2].items.map(\.artist) == ["B2", "B3", "B4", "B5"])
    }

    @Test func doesntAskOlderServerWithoutArtistImagesFeature() async throws {
        let images = makeImages()
        // First connect to a newer server and cache an image.
        images.handle(Self.info(artistImages: true, serverID: "new-server"))
        let first = images.images(of: "Bach")
        try await waitForRequests(1)
        images.handle(Self.artistImage("Bach", data: "BACH"))
        #expect(await all(first) == ["BACH"])
        #expect(images.isSupported)

        // Now connect to an older Clementine without SERVER_FEATURE_ARTIST_IMAGES.
        images.handle(Self.info(artistImages: false, serverID: "old-server"))
        #expect(!images.isSupported)
        #expect(images.cachedData(of: "Bach") == nil)
        images.setBackgroundArtists(["Bach", "Mozart"])
        let stream = images.images(of: "Bach")
        try await Task.sleep(for: .milliseconds(60))
        #expect(sent.requests.count == 1)
        _ = stream
    }

    @Test func keepsEachServersImagesApart() async throws {
        let images = makeImages()
        images.handle(Self.info(serverID: "one"))
        let first = images.images(of: "Chopin")
        try await waitForRequests(1)
        images.handle(Self.artistImage("Chopin", hash: "h1", data: "ONE"))
        #expect(await all(first) == ["ONE"])

        images.handle(Self.info(serverID: "two"))
        #expect(images.cachedData(of: "Chopin") == nil)
        let second = images.images(of: "Chopin")
        try await waitForRequests(2)
        #expect(!sent.requests[1].items[0].hasKnownHash)
        images.handle(Self.artistImage("Chopin", hash: "h2", data: "TWO"))
        #expect(await all(second) == ["TWO"])
    }

    @Test func disconnectedPausesBackgroundFillAndReconnectResumes() async throws {
        let images = makeImages(delay: .milliseconds(10), backgroundDelay: .milliseconds(25), backgroundBatchSize: 2)
        images.handle(Self.info())
        images.setBackgroundArtists(["A1", "A2", "A3"])
        try await waitForRequests(1)
        #expect(sent.requests[0].items.map(\.artist) == ["A1", "A2"])

        // Connection drops before server answers.
        images.disconnected()
        try await Task.sleep(for: .milliseconds(60))
        #expect(sent.requests.count == 1)

        // Reconnect: background fill resumes cleanly.
        images.handle(Self.info())
        try await waitForRequests(2)
        #expect(sent.requests[1].items.map(\.artist) == ["A1", "A2"])
    }

    @Test func libraryStoreAllArtistsExcludesCompilationsAndEmptyNames() async throws {
        let dir = URL.temporaryDirectory.appending(path: "lib-artists-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = LibraryStore(directory: dir)
        let db = try Database(path: await store.fileURL.path)
        try db.execute("""
            CREATE TABLE songs (
                title TEXT, album TEXT, artist TEXT, albumartist TEXT,
                track INTEGER, disc INTEGER, year INTEGER, genre TEXT,
                filename BLOB, effective_compilation INTEGER, unavailable INTEGER
            );
            INSERT INTO songs VALUES
                ('Nocturne', 'Nocturnes', 'Frédéric Chopin', '', 1, 1, 1832, 'Classical', 'file:///1', 0, 0),
                ('Clair de lune', 'Suite', 'Claude Debussy', 'Debussy Ensemble', 1, 1, 1905, 'Classical', 'file:///2', 0, 0),
                ('Compilation Track', 'Hits', 'Comp Artist', '', 1, 1, 2000, 'Pop', 'file:///3', 1, 0),
                ('Untitled', 'Unknown', '', '', 1, 1, 2000, '', 'file:///4', 0, 0);
            """)

        let artists = try await store.allArtists()
        #expect(artists == ["Debussy Ensemble", "Frédéric Chopin"])

        let trackArtists = try await store.allArtists(grouping: .artistAlbum)
        #expect(trackArtists == ["Claude Debussy", "Frédéric Chopin"])
    }

    @Test func treatsEmptyAndOversizedOkResponsesAsNoImage() async throws {
        let images = makeImages()
        images.handle(Self.info())
        let seed = images.images(of: "Chopin")
        try await waitForRequests(1)
        images.handle(Self.artistImage("Chopin", .ok, hash: "h1", data: "valid"))
        #expect(await all(seed) == ["valid"])

        // New connection: empty .ok clears stale cached image just like .noImage.
        images.handle(Self.info())
        let emptyResp = images.images(of: "Chopin")
        try await waitForRequests(2)
        images.handle(Self.artistImage("Chopin", .ok, hash: "h2", data: ""))
        #expect(await all(emptyResp) == ["valid", nil])
        #expect(images.cachedData(of: "Chopin") == nil)

        // Oversized (> 1 MB) .ok payload is also rejected and not cached.
        let oversized = images.images(of: "Debussy")
        try await waitForRequests(3)
        let bigMsg = RemoteMessage(.artistImage) {
            $0.responseArtistImage.artist = "Debussy"
            $0.responseArtistImage.status = .ok
            $0.responseArtistImage.hash = "big"
            $0.responseArtistImage.data = Data(count: LibraryArtistImages.maxImageBytes + 1)
        }
        images.handle(bigMsg)
        #expect(await all(oversized) == [])
        #expect(images.cachedData(of: "Debussy") == nil)
    }

    @Test func ignoresUnexpectedArtistImageResponses() async throws {
        let images = makeImages()
        images.handle(Self.info())
        // Server pushes an unrequested artist image.
        images.handle(Self.artistImage("Unsolicited", .ok, hash: "h1", data: "SPAM"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(images.cachedData(of: "Unsolicited") == nil)

        // When the UI later asks for it, it is still requested fresh without known_hash.
        let stream = images.images(of: "Unsolicited")
        try await waitForRequests(1)
        #expect(sent.requests[0].items.map(\.artist) == ["Unsolicited"])
        #expect(!sent.requests[0].items[0].hasKnownHash)
        images.handle(Self.artistImage("Unsolicited", .ok, hash: "h2", data: "REAL"))
        #expect(await all(stream) == ["REAL"])
    }

    @Test func reRequestsWithoutKnownHashWhenNotModifiedEntryWasEvictedFromDisk() async throws {
        let images = makeImages()
        images.handle(Self.info())
        let initial = images.images(of: "Satie")
        try await waitForRequests(1)
        images.handle(Self.artistImage("Satie", .ok, hash: "h1", data: "OLD"))
        #expect(await all(initial) == ["OLD"])

        // Fresh instance reads known_hash from disk for its request, then disk cache is wiped
        // before NOT_MODIFIED arrives.
        let later = makeImages()
        later.handle(Self.info())
        let stream = later.images(of: "Satie")
        try await waitForRequests(2)
        #expect(sent.requests[1].items[0].knownHash == "h1")

        try FileManager.default.removeItem(at: folder)
        later.handle(Self.artistImage("Satie", .notModified, hash: "h1"))

        // Should drop from answered and re-request without known_hash.
        try await waitForRequests(3)
        #expect(sent.requests[2].items.map(\.artist) == ["Satie"])
        #expect(!sent.requests[2].items[0].hasKnownHash)
        later.handle(Self.artistImage("Satie", .ok, hash: "h1", data: "FRESH"))
        #expect(await all(stream) == ["OLD", "FRESH"])
    }

    @Test func watchdogUnblocksBackgroundFillWhenServerDropsAnItem() async throws {
        let images = makeImages(
            delay: .milliseconds(10),
            backgroundDelay: .milliseconds(15),
            backgroundBatchSize: 2,
            requestTimeout: .milliseconds(60)
        )
        images.handle(Self.info())
        images.setBackgroundArtists(["B1", "B2", "B3", "B4"])

        try await waitForRequests(1)
        #expect(sent.requests[0].items.map(\.artist) == ["B1", "B2"])

        // Server answers B1 but silently drops B2.
        images.handle(Self.artistImage("B1", .ok, hash: "h1", data: "1"))

        // After watchdog timeout, background fill skips stalled B2 and moves on to B3, B4.
        try await waitForRequests(2)
        #expect(sent.requests[1].items.map(\.artist) == ["B3", "B4"])
    }
}
