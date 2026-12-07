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

        let candidates = Self.lookupCandidates(for: track)
        var lastHardError: LyricsServiceError?
        var sawNotFound = false

        for (index, candidate) in candidates.enumerated() {
            do {
                let exactResponse = try await request(path: "/api/get", track: candidate, includeAlbum: index == 0)
                if exactResponse.status == 200 {
                    if let record = try? JSONDecoder().decode(APIRecord.self, from: exactResponse.data),
                       let document = Self.document(from: record) {
                        cache[key] = CacheEntry(savedAt: .now, document: document)
                        persistCache()
                        return document
                    }
                } else if exactResponse.status == 404 {
                    sawNotFound = true
                } else if exactResponse.status == 429 {
                    throw LyricsServiceError.rateLimited
                } else if exactResponse.status == 400 {
                    lastHardError = .invalidTrackMetadata
                } else if exactResponse.status >= 500 {
                    NSLog("NotchMe lyrics exact lookup server error (%d) for %@", exactResponse.status, candidate.title)
                }
            } catch let error as LyricsServiceError {
                if case .rateLimited = error { throw error }
                if case .invalidTrackMetadata = error { lastHardError = error; continue }
                NSLog("NotchMe lyrics exact lookup failed: %@", String(describing: error))
            } catch {
                NSLog("NotchMe lyrics exact lookup failed: %@", String(describing: error))
            }
        }

        // The exact endpoint can return no-lyrics/404 for one edition. Search broadly.
        do {
            if let fallback = try await search(track: track), let document = Self.document(from: fallback) {
                cache[key] = CacheEntry(savedAt: .now, document: document)
                persistCache()
                return document
            }
        } catch let error as LyricsServiceError {
            if case .rateLimited = error { throw error }
            // For network/search hiccups, fall through to a friendly error below.
            NSLog("NotchMe lyrics search failed: %@", String(describing: error))
            if lastHardError == nil { lastHardError = error }
        } catch {
            NSLog("NotchMe lyrics search failed: %@", String(describing: error))
        }

        if let lastHardError, !sawNotFound {
            throw lastHardError
        }
        throw LyricsServiceError.notFound
    }

    private static func document(from record: APIRecord) -> LyricsDocument? {
        let syncedLines = record.syncedLyrics.map(LRCParser.parseSynced) ?? []
        if !syncedLines.isEmpty { return LyricsDocument(lines: syncedLines, isSynced: true) }

        // Some records may contain plain lyrics but malformed/empty synced payloads.
        if let plain = record.plainLyrics {
            let plainLines = LRCParser.parsePlain(plain)
            if !plainLines.isEmpty { return LyricsDocument(lines: plainLines, isSynced: false) }
        }

        // Last resort: parse any synced-looking text from plain lyrics (rare formatting cases).
        if let plain = record.plainLyrics {
            let recovered = LRCParser.parseSynced(plain)
            if !recovered.isEmpty { return LyricsDocument(lines: recovered, isSynced: true) }
        }
        return nil
    }

    private func search(track: LyricsTrack) async throws -> APIRecord? {
        let candidates = Self.lookupCandidates(for: track)
        var records: [APIRecord] = []
        var best: APIRecord?

        for candidate in candidates.prefix(3) {
            let structured = try await request(path: "/api/search", track: candidate, includeAlbum: false)
            if structured.status == 200 {
                records.append(contentsOf: (try? JSONDecoder().decode([APIRecord].self, from: structured.data)) ?? [])
            } else if structured.status == 429 {
                throw LyricsServiceError.rateLimited
            }
            best = Self.bestMatch(in: records, for: track) ?? Self.bestMatch(in: records, for: candidate)
            if let best, !((best.syncedLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                return best
            }
        }

        if best == nil {
            // Broad query is the most forgiving (q=title artist).
            let broadTrack = candidates.first(where: { !$0.artist.isEmpty }) ?? track
            let broad = try await request(path: "/api/search", track: broadTrack, includeAlbum: false, broadSearch: true)
            if broad.status == 200 {
                records.append(contentsOf: (try? JSONDecoder().decode([APIRecord].self, from: broad.data)) ?? [])
            } else if broad.status == 429 {
                throw LyricsServiceError.rateLimited
            }
            best = Self.bestMatch(in: records, for: track) ?? Self.bestMatch(in: records, for: broadTrack)
        }

        // Prefer synced lyrics when scores are close by picking best synced first.
        if let synced = Self.bestMatch(in: records.filter { !(($0.syncedLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }, for: track) {
            return synced
        }
        return best
    }

    private static func bestMatch(in records: [APIRecord], for track: LyricsTrack) -> APIRecord? {
        let title = Self.normalize(track.title)
        let artist = Self.normalize(track.artist)
        return records
            .filter {
                let candidateTitle = Self.normalize($0.trackName ?? $0.name ?? "")
                let titleMatches = candidateTitle == title || candidateTitle.contains(title) || title.contains(candidateTitle)
                let hasLyrics = !($0.syncedLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !($0.plainLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                guard !title.isEmpty, !candidateTitle.isEmpty, titleMatches, hasLyrics else { return false }
                let candidateArtist = Self.normalize($0.artistName ?? "")
                if artist.isEmpty || candidateArtist.isEmpty { return true }
                // Loose match handles "Coldplay" vs "Coldplay feat. X" and minor metadata noise.
                return candidateArtist == artist || candidateArtist.contains(artist) || artist.contains(candidateArtist)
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
        var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 12)
        request.setValue("NotchMe/0.2 (https://github.com/imaj2793/NotchMe)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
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
        [track.title, track.artist]
            .map(normalize)
            .joined(separator: "|")
    }

    private static func lookupCandidates(for track: LyricsTrack) -> [LyricsTrack] {
        var results: [LyricsTrack] = []
        var seen = Set<String>()

        func add(_ title: String, _ artist: String, _ album: String, _ duration: TimeInterval) {
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanTitle.isEmpty else { return }
            let key = [cleanTitle, cleanArtist, album, String(Int(duration.rounded()))].map(normalize).joined(separator: "|")
            guard seen.insert(key).inserted else { return }
            results.append(LyricsTrack(title: cleanTitle, artist: cleanArtist, album: album, duration: duration))
        }

        let baseTitle = track.title
        let baseArtist = track.artist
        let baseAlbum = track.album
        let baseDuration = track.duration

        add(baseTitle, baseArtist, baseAlbum, baseDuration)
        add(baseTitle, baseArtist, "", baseDuration) // album mismatch is common across services

        let strippedTitle = stripTitleNoise(baseTitle)
        if strippedTitle != baseTitle {
            add(strippedTitle, baseArtist, baseAlbum, baseDuration)
            add(strippedTitle, baseArtist, "", baseDuration)
        }

        let primaryArtist = primaryArtistName(baseArtist)
        if primaryArtist != baseArtist {
            add(baseTitle, primaryArtist, "", baseDuration)
            if strippedTitle != baseTitle { add(strippedTitle, primaryArtist, "", baseDuration) }
        }

        // Last resort: title-only can help when artist metadata is noisy, but matching stays guarded.
        if !primaryArtist.isEmpty {
            add(baseTitle, "", "", baseDuration)
            if strippedTitle != baseTitle { add(strippedTitle, "", "", baseDuration) }
        }

        return results
    }

    private static func stripTitleNoise(_ value: String) -> String {
        var result = value
        let patterns = [
            #"(?i)\s*[\(\[][^)\]]*(feat\.?|ft\.?|featuring|with|remaster(ed)?|live|mono|stereo|version|edit|mix|deluxe|acoustic|explicit)[^)\]]*[\)\]]"#,
            #"(?i)\s*-\s*(remaster(ed)?(?:\s+\d{2,4})?.*|live.*|mono.*|stereo.*|acoustic.*|radio edit.*|single version.*)$"#,
            #"(?i)\s+(feat\.?|ft\.?|featuring)\s+.*$"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
            }
        }
        result = result.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func primaryArtistName(_ value: String) -> String {
        let separators = [",", "&", " x ", " X ", " feat. ", " feat ", " ft. ", " ft ", " featuring ", " with "]
        var result = value
        for separator in separators {
            if let range = result.range(of: separator, options: .caseInsensitive) {
                result = String(result[..<range.lowerBound])
                break
            }
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalize(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .filter { $0.isLetter || $0.isNumber }
    }
}
