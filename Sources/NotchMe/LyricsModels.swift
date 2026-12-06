import Foundation

struct LyricsTrack: Hashable, Sendable {
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval

    init(snapshot: MediaSnapshot) {
        title = snapshot.title
        artist = snapshot.artist
        album = snapshot.album
        duration = snapshot.duration
    }
}

struct LyricLine: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let time: TimeInterval
    let text: String

    init(id: UUID = UUID(), time: TimeInterval, text: String) {
        self.id = id
        self.time = time
        self.text = text
    }
}

struct LyricsDocument: Codable, Sendable {
    let lines: [LyricLine]
    let isSynced: Bool
}
