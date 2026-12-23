import CryptoKit
import Foundation

/// Covers Clementine sent, kept in a folder of their own so they show at once the next time. The
/// ones not used for longest go when they take too much space.
actor CoverCache {
    struct Cover: Codable, Equatable {
        /// What Clementine calls this cover, to ask whether it has changed.
        var hash: String
        /// The image.
        var data: Data
    }

    private let folder: URL
    /// In bytes.
    private let limit: Int
    /// How much the folder holds, once it's been counted.
    private var size: Int?

    init(folder: URL, limit: Int = 20_000_000) {
        self.folder = folder
        self.limit = limit
    }

    /// The cover of [songURL], in the library of the Clementine called [serverID].
    func cover(of songURL: String, serverID: String) -> Cover? {
        let file = file(songURL, serverID)
        guard let data = try? Data(contentsOf: file),
            let cover = try? PropertyListDecoder().decode(Cover.self, from: data)
        else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: file.path)
        return cover
    }

    func store(_ cover: Cover, of songURL: String, serverID: String) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(cover) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Without space for it, it's asked for again another time.
        guard (try? data.write(to: file(songURL, serverID), options: .atomic)) != nil else { return }
        // Counts one that's replaced twice, until the next trim.
        size = size.map { $0 + data.count }
        trim()
    }

    /// Whether a cover for [songURL] in [serverID]'s library is kept on disk, without updating its
    /// last-used time.
    func contains(_ songURL: String, serverID: String) -> Bool {
        FileManager.default.fileExists(atPath: file(songURL, serverID).path)
    }

    func remove(_ songURL: String, serverID: String) {
        try? FileManager.default.removeItem(at: file(songURL, serverID))
    }

    private func file(_ songURL: String, _ serverID: String) -> URL {
        let digest = SHA256.hash(data: Data("\(serverID)\n\(songURL)".utf8))
        return folder.appending(path: digest.map { String(format: "%02x", $0) }.joined())
    }

    private func trim() {
        if let size, size <= limit { return }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let contents = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        let files = contents.compactMap { url -> (url: URL, size: Int, used: Date)? in
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        var total = files.reduce(0) { $0 + $1.size }
        if total > limit {
            for file in files.sorted(by: { $0.used < $1.used }) {
                // Leaves some room, so the next cover doesn't need another trim.
                if total <= limit * 9 / 10 { break }
                try? FileManager.default.removeItem(at: file.url)
                total -= file.size
            }
        }
        size = total
    }
}
