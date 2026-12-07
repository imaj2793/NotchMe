import Foundation

enum LyricsServiceError: LocalizedError {
    case notFound
    case invalidResponse
    case invalidTrackMetadata
    case rateLimited
    case server(status: Int)

    var errorDescription: String? {
        switch self {
        case .notFound: "Lirik untuk lagu ini tidak ditemukan di LRCLIB."
        case .invalidResponse: "Respons layanan lirik tidak valid."
        case .invalidTrackMetadata: "Data judul, artis, atau durasi lagu tidak valid."
        case .rateLimited: "LRCLIB sedang membatasi permintaan. Tunggu sebentar lalu coba lagi."
        case .server(let status): "LRCLIB tidak dapat memuat lirik (HTTP \(status))."
        }
    }
}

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

        var record: APIRecord?
        let exactResponse = try await request(path: "/api/get", track: track, includeAlbum: true)
        if exactResponse.status == 200 {
            record = try? JSONDecoder().decode(APIRecord.self, from: exactResponse.data)
        } else if exactResponse.status == 429 {
            throw LyricsServiceError.rateLimited
        } else {
            // Album editions and durations can differ between streaming
            // services. Retry the exact lookup using only title and artist.
            let relaxedResponse = try await request(path: "/api/get", track: track, includeAlbum: false)
            if relaxedResponse.status == 200 {
                record = try? JSONDecoder().decode(APIRecord.self, from: relaxedResponse.data)
            } else if relaxedResponse.status == 429 {
                throw LyricsServiceError.rateLimited
            } else if exactResponse.status == 400 || relaxedResponse.status == 400 {
                throw LyricsServiceError.invalidTrackMetadata
            } else if exactResponse.status >= 500 || relaxedResponse.status >= 500 {
                // Search can still succeed while the exact endpoint is having trouble.
            }
        }

        // The exact endpoint can return a valid track record without lyrics. Search
        // for another edition (often the synced version) before declaring no match.
        if let record, let document = Self.document(from: record) {
            cache[key] = CacheEntry(savedAt: .now, document: document)
            persistCache()
            return document
        }
        if let fallback = try await search(track: track), let document = Self.document(from: fallback) {
            cache[key] = CacheEntry(savedAt: .now, document: document)
            persistCache()
            return document
        }
        throw LyricsServiceError.notFound
    }

    private static func document(from record: APIRecord) -> LyricsDocument? {
        let syncedLines = record.syncedLyrics.map(LRCParser.parseSynced) ?? []
        if !syncedLines.isEmpty { return LyricsDocument(lines: syncedLines, isSynced: true) }
        if let plain = record.plainLyrics {
            let plainLines = LRCParser.parsePlain(plain)
            if !plainLines.isEmpty { return LyricsDocument(lines: plainLines, isSynced: false) }
        }
        return nil
    }

    private func search(track: LyricsTrack) async throws -> APIRecord? {
        let structured = try await request(path: "/api/search", track: track, includeAlbum: false)
        var records: [APIRecord] = []
        if structured.status == 200 {
            records = (try? JSONDecoder().decode([APIRecord].self, from: structured.data)) ?? []
        }
        if Self.bestMatch(in: records, for: track) == nil {
            let broad = try await request(path: "/api/search", track: track, includeAlbum: false, broadSearch: true)
            if broad.status == 200 {
                records += (try? JSONDecoder().decode([APIRecord].self, from: broad.data)) ?? []
            }
        }
        return Self.bestMatch(in: records, for: track)
    }

    private static func bestMatch(in records: [APIRecord], for track: LyricsTrack) -> APIRecord? {
        let title = Self.normalize(track.title)
        return records
            .filter {
                let candidateTitle = Self.normalize($0.trackName ?? $0.name ?? "")
                let titleMatches = candidateTitle == title || candidateTitle.contains(title) || title.contains(candidateTitle)
                let hasLyrics = !($0.syncedLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !($0.plainLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return !title.isEmpty && !candidateTitle.isEmpty && titleMatches && hasLyrics
            }
            .min { lhs, rhs in Self.matchScore(lhs, for: track) < Self.matchScore(rhs, for: track) }
    }

    private func request(path: String, track: LyricsTrack, includeAlbum: Bool, broadSearch: Bool = false) async throws -> (data: Data, status: Int) {
        guard var components = URLComponents(string: "https://lrclib.net\(path)") else { throw LyricsServiceError.invalidResponse }
        var items: [URLQueryItem]
        if broadSearch {
            items = [URLQueryItem(name: "q", value: "\(track.title) \(track.artist)")]
        } else {
            items = [
                URLQueryItem(name: "track_name", value: track.title),
                URLQueryItem(name: "artist_name", value: track.artist)
            ]
        }
        if includeAlbum {
            if !track.album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items.append(URLQueryItem(name: "album_name", value: track.album))
            }
            if (1...3600).contains(track.duration) {
                items.append(URLQueryItem(name: "duration", value: String(Int(track.duration.rounded()))))
            }
        }
        components.queryItems = items
        guard let url = components.url else { throw LyricsServiceError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
        request.setValue("NotchMe/0.2 (https://github.com/imaj2793/NotchMe)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw LyricsServiceError.invalidResponse }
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

    private static func matchScore(_ record: APIRecord, for track: LyricsTrack) -> Double {
        let recordTitle = normalize(record.trackName ?? record.name ?? "")
        let title = normalize(track.title)
        let recordArtist = normalize(record.artistName ?? "")
        let artist = normalize(track.artist)
        let titlePenalty = recordTitle == title ? 0.0 : 5.0
        let artistPenalty: Double
        if recordArtist == artist {
            artistPenalty = 0
        } else if !recordArtist.isEmpty && !artist.isEmpty && (recordArtist.contains(artist) || artist.contains(recordArtist)) {
            artistPenalty = 8
        } else {
            artistPenalty = 24
        }
        let album = normalize(track.album)
        let recordAlbum = normalize(record.albumName ?? "")
        let albumPenalty = album.isEmpty || recordAlbum == album ? 0.0 : 10.0
        let durationPenalty = record.duration != nil && track.duration > 0
            ? min(60, abs((record.duration ?? 0) - track.duration) * 2)
            : 8
        return titlePenalty + artistPenalty + albumPenalty + durationPenalty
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
