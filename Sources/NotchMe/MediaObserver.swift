import AppKit
import Foundation

struct MediaSnapshot: Equatable, Sendable {
    let title: String
    let artist: String
    let album: String
    let position: TimeInterval
    let duration: TimeInterval
    let isPlaying: Bool
    let observedAt: Date

    func position(at date: Date = .now) -> TimeInterval {
        guard isPlaying else { return position }
        return min(max(duration, 0), max(0, position + date.timeIntervalSince(observedAt)))
    }
}

struct MediaObservation: Sendable {
    let snapshot: MediaSnapshot?
    let needsAutomationPermission: Bool
    let message: String?
}

/// Reads the currently selected macOS music player using its supported
/// AppleScript dictionary. MediaRemote is intentionally avoided because it is
/// a private framework.
@MainActor
final class MediaObserver {
    func read(player: String) async -> MediaObservation {
        guard player == "Music" || player == "Spotify" else {
            return MediaObservation(snapshot: nil, needsAutomationPermission: false, message: "Pemutar tidak dikenal.")
        }
        let result = await Self.run(Self.metadataScript(for: player))
        guard let text = result.value else {
            return MediaObservation(
                snapshot: nil,
                needsAutomationPermission: result.failed,
                message: result.failed ? "Izinkan NotchMe mengontrol pemutar musik di System Settings → Privacy & Security → Automation." : "Pemutar belum tersedia."
            )
        }
        let fields = text.components(separatedBy: "¦")
        guard fields.count == 6, fields[0] != "__NO_TRACK__" else {
            return MediaObservation(snapshot: nil, needsAutomationPermission: false,
                                    message: "Tidak ada lagu yang sedang diputar di \(player == "Music" ? "Apple Music" : "Spotify").")
        }
        let snapshot = MediaSnapshot(
            title: fields[0], artist: fields[1], album: fields[2],
            position: Double(fields[3]) ?? 0,
            duration: Double(fields[4]) ?? 0,
            isPlaying: fields[5] == "playing",
            observedAt: .now
        )
        return MediaObservation(snapshot: snapshot, needsAutomationPermission: false, message: nil)
    }

    func artwork(for player: String) async -> Data? {
        switch player {
        case "Music":
            return await Self.runData(#"tell application "Music" to get raw data of artwork 1 of current track"#)
        case "Spotify":
            let result = await Self.run(#"tell application "Spotify" to get artwork url of current track"#)
            guard let rawURL = result.value,
                  let url = URL(string: rawURL),
                  url.scheme == "https",
                  let host = url.host,
                  host == "i.scdn.co" || host.hasSuffix(".scdn.co") else { return nil }
            do {
                var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 8)
                request.setValue("NotchMe/0.2", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let response = response as? HTTPURLResponse,
                      (200..<300).contains(response.statusCode),
                      response.mimeType?.hasPrefix("image/") == true else { return nil }
                return data
            } catch {
                return nil
            }
        default:
            return nil
        }
    }

    func send(_ command: String, to player: String) async {
        guard player == "Music" || player == "Spotify",
              ["playpause", "previous track", "next track"].contains(command) else { return }
        _ = await Self.run("tell application \"\(player)\" to \(command)")
    }

    func seek(to seconds: TimeInterval, in player: String) async {
        guard player == "Music" || player == "Spotify" else { return }
        let safePosition = max(0, Int(seconds.rounded(.down)))
        _ = await Self.run("tell application \"\(player)\" to set player position to \(safePosition)")
    }

    private static func metadataScript(for player: String) -> String {
        """
        if application "\(player)" is not running then return "__NO_TRACK__"
        tell application "\(player)"
            try
                if player state is stopped then return "__NO_TRACK__"
                set trackTitle to name of current track as text
                set trackArtist to artist of current track as text
                set trackAlbum to album of current track as text
                set trackPosition to player position as text
                set trackDuration to (duration of current track) / 1000 as text
                set playState to player state as text
                return trackTitle & "¦" & trackArtist & "¦" & trackAlbum & "¦" & trackPosition & "¦" & trackDuration & "¦" & playState
            on error
                return "__NO_TRACK__"
            end try
        end tell
        """
    }

    private nonisolated static func run(_ script: String) async -> (value: String?, failed: Bool) {
        await Task.detached(priority: .utility) {
            guard let appleScript = NSAppleScript(source: script) else { return (nil, true) }
            var error: NSDictionary?
            let result = appleScript.executeAndReturnError(&error)
            return (error == nil ? result.stringValue : nil, error != nil)
        }.value
    }

    private nonisolated static func runData(_ script: String) async -> Data? {
        await Task.detached(priority: .utility) {
            guard let appleScript = NSAppleScript(source: script) else { return nil }
            var error: NSDictionary?
            let result = appleScript.executeAndReturnError(&error)
            guard error == nil, result.descriptorType == typeData else { return nil }
            return result.data
        }.value
    }
}
