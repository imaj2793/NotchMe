import Foundation

actor LyricsService {
    private struct APIRecord: Decodable {
        let trackName: String?
        let name: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    private struct CacheEntry: Codable {
        let savedAt: Date
        let document: LyricsDocument
    }

    private enum ServiceError: Error {
        case notFound
        case badResponse
        case server(status: Int)
    }

    private let cacheFile: URL
    private var cache: [String: CacheEntry]

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let directory = base.appendingPathComponent("NotchMe", isDirectory: true)
        cacheFile = directory.appendingPathComponent("lyrics-cache.json")
        if let data = try? Data(contentsOf: cacheFile),
           let decoded = try? JSONDecoder().decode([String: CacheEntry].self, from: data) {
            cache = decoded
        } else {
            cache = [:]
        }
    }

    func lyrics(for track: LyricsTrack) async throws -> LyricsDocument {
        let key = Self.cacheKey(for: track)
        if let cached = cache[key] { return cached.document }

        let record: APIRecord
        let exactResponse = try await request(path: "/api/get", track: track, includeAlbum: true)
        if exactResponse.status == 200 {
            record = try JSONDecoder().decode(APIRecord.self, from: exactResponse.data)
        } else if exactResponse.status == 404,
                  let fallback = try await search(track: track) {
            record = fallback
        } else if exactResponse.status == 404 {
            throw ServiceError.notFound
        } else {
            throw ServiceError.server(status: exactResponse.status)
        }

        let syncedLines = record.syncedLyrics.map(LRCParser.parseSynced) ?? []
        let document: LyricsDocument
        if !syncedLines.isEmpty {
            document = LyricsDocument(lines: syncedLines, isSynced: true)
        } else if let plain = record.plainLyrics {
            document = LyricsDocument(lines: LRCParser.parsePlain(plain), isSynced: false)
        } else {
            throw ServiceError.notFound
        }
        guard !document.lines.isEmpty else { throw ServiceError.notFound }
        cache[key] = CacheEntry(savedAt: .now, document: document)
        persistCache()
        return document
    }

    private func search(track: LyricsTrack) async throws -> APIRecord? {
        let response = try await request(path: "/api/search", track: track, includeAlbum: false)
        guard response.status == 200 else { return nil }
        let records = try JSONDecoder().decode([APIRecord].self, from: response.data)
        let title = Self.normalize(track.title)
        let artist = Self.normalize(track.artist)
        return records
            .filter {
                Self.normalize($0.trackName ?? $0.name ?? "") == title
                    && Self.normalize($0.artistName ?? "") == artist
                    && ($0.syncedLyrics != nil || $0.plainLyrics != nil)
            }
            .min { lhs, rhs in score(lhs, for: track) < score(rhs, for: track) }
    }

    private func request(path: String, track: LyricsTrack, includeAlbum: Bool) async throws -> (data: Data, status: Int) {
        guard var components = URLComponents(string: "https://lrclib.net\(path)") else { throw ServiceError.badResponse }
        var items = [
            URLQueryItem(name: "track_name", value: track.title),
            URLQueryItem(name: "artist_name", value: track.artist)
        ]
        if includeAlbum {
            items.append(URLQueryItem(name: "album_name", value: track.album))
            if track.duration > 0 {
                items.append(URLQueryItem(name: "duration", value: String(Int(track.duration.rounded()))))
            }
        }
        components.queryItems = items
        guard let url = components.url else { throw ServiceError.badResponse }
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
        request.setValue("NotchMe/0.2 (macOS; synced lyrics)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw ServiceError.badResponse }
        return (data, response.statusCode)
    }

    private func persistCache() {
        do {
            try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(cache)
            try data.write(to: cacheFile, options: .atomic)
        } catch {
            NSLog("NotchMe lyrics cache write failed: %@", String(describing: error))
        }
    }

    private func score(_ record: APIRecord, for track: LyricsTrack) -> Double {
        let albumPenalty = Self.normalize(record.albumName ?? "") == Self.normalize(track.album) ? 0.0 : 10.0
        return albumPenalty + abs((record.duration ?? track.duration) - track.duration)
    }

    private static func cacheKey(for track: LyricsTrack) -> String {
        [track.title, track.artist, track.album, String(Int(track.duration.rounded()))]
            .map(normalize)
            .joined(separator: "|")
    }

    private static func normalize(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .filter { $0.isLetter || $0.isNumber }
    }
}
