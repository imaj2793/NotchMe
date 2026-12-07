import AppKit
import CoreAudio
import Foundation

struct MediaSnapshot: Equatable, Sendable {
    let title: String
    let artist: String
    let album: String
    let position: TimeInterval
    let duration: TimeInterval
    let isPlaying: Bool
    let observedAt: Date
    let bundleID: String?
    let sourceName: String
    let canControl: Bool
    let isTrackMetadata: Bool

    init(title: String, artist: String, album: String, position: TimeInterval, duration: TimeInterval,
         isPlaying: Bool, observedAt: Date, bundleID: String? = nil, sourceName: String = "",
         canControl: Bool = false, isTrackMetadata: Bool = false) {
        self.title = title
        self.artist = artist
        self.album = album
        self.position = position
        self.duration = duration
        self.isPlaying = isPlaying
        self.observedAt = observedAt
        self.bundleID = bundleID
        self.sourceName = sourceName
        self.canControl = canControl
        self.isTrackMetadata = isTrackMetadata
    }

    func position(at date: Date = .now) -> TimeInterval {
        let base = max(0, position)
        guard isPlaying else { return duration > 0 ? min(duration, base) : base }
        let elapsed = base + max(0, date.timeIntervalSince(observedAt))
        if duration > 0 { return min(duration, elapsed) }
        // Some players can briefly report duration as 0; keep the bar moving.
        return elapsed
    }
}

struct MediaObservation: Sendable {
    let snapshot: MediaSnapshot?
    let needsAutomationPermission: Bool
    let message: String?
}

/// Reads now-playing media. For Apple Music/Spotify it uses their AppleScript
/// dictionaries for full metadata/control. For other sources (browsers, chat apps,
/// calls/VC, etc.) it detects active CoreAudio processes so the notch can identify
/// what app is currently producing audio. MediaRemote is intentionally avoided.
@MainActor
final class MediaObserver {
    func read(player: String) async -> MediaObservation {
        switch player {
        case "Music", "Spotify":
            return await readScriptedPlayer(player)
        case "Auto":
            return await readAnySource()
        default:
            return MediaObservation(snapshot: nil, needsAutomationPermission: false, message: "Pemutar tidak dikenal.")
        }
    }

    private func readScriptedPlayer(_ player: String) async -> MediaObservation {
        let result = await Self.run(Self.metadataScript(for: player))
        guard let text = result.value else {
            // In Auto mode callers may fall back; for explicit selection show message.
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
        func parseDouble(_ raw: String) -> Double {
            // AppleScript/locale may return decimals with comma.
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
            return Double(normalized) ?? 0
        }
        let bundleID = player == "Spotify" ? "com.spotify.client" : "com.apple.Music"
        let sourceName = player == "Spotify" ? "Spotify" : "Apple Music"
        let snapshot = MediaSnapshot(
            title: fields[0], artist: fields[1], album: fields[2],
            position: parseDouble(fields[3]),
            duration: parseDouble(fields[4]),
            isPlaying: fields[5] == "playing",
            observedAt: .now,
            bundleID: bundleID,
            sourceName: sourceName,
            canControl: true,
            isTrackMetadata: true
        )
        return MediaObservation(snapshot: snapshot, needsAutomationPermission: false, message: nil)
    }

    private func readAnySource() async -> MediaObservation {
        // Prefer players with rich metadata/control when they are actively playing.
        for player in ["Music", "Spotify"] {
            let result = await readScriptedPlayer(player)
            if let snapshot = result.snapshot, snapshot.isPlaying {
                return result
            }
        }
        // Fall back to any app currently producing audio (browser, WhatsApp, VC/call, etc.).
        if let app = Self.activeAudioApplication() {
            let name = app.localizedName ?? app.bundleIdentifier ?? "Aplikasi"
            let detail = Self.audioActivityDetail(for: name, bundleID: app.bundleIdentifier)
            let snapshot = MediaSnapshot(
                title: name,
                artist: detail,
                album: "",
                position: 0,
                duration: 0,
                isPlaying: true,
                observedAt: .now,
                bundleID: app.bundleIdentifier,
                sourceName: name,
                canControl: false,
                isTrackMetadata: false
            )
            return MediaObservation(snapshot: snapshot, needsAutomationPermission: false, message: nil)
        }
        // If a scripted player is paused/open with a track, show it.
        for player in ["Music", "Spotify"] {
            let result = await readScriptedPlayer(player)
            if result.snapshot != nil {
                return result
            }
        }
        return MediaObservation(
            snapshot: nil,
            needsAutomationPermission: false,
            message: "Tidak ada audio yang terdeteksi. Putar media atau mulai panggilan dari aplikasi apa pun."
        )
    }

    func artwork(for player: String, bundleID: String? = nil) async -> Data? {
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
            // Generic source: use app icon as artwork fallback.
            guard let bundleID,
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 256, height: 256)
            return icon.tiffRepresentation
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
        // Apple Music reports track duration in seconds; Spotify reports milliseconds.
        let durationExpr = player == "Spotify"
            ? "(duration of current track) / 1000"
            : "duration of current track"
        return """
        if application "\(player)" is not running then return "__NO_TRACK__"
        tell application "\(player)"
            try
                if player state is stopped then return "__NO_TRACK__"
                set trackTitle to name of current track as text
                set trackArtist to artist of current track as text
                set trackAlbum to album of current track as text
                set trackPosition to player position as text
                set trackDuration to \(durationExpr) as text
                set playState to player state as text
                return trackTitle & "¦" & trackArtist & "¦" & trackAlbum & "¦" & trackPosition & "¦" & trackDuration & "¦" & playState
            on error
                return "__NO_TRACK__"
            end try
        end tell
        """
    }

    private static func activeAudioApplication() -> NSRunningApplication? {
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var listSize: UInt32 = 0
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(systemObject, &listAddress, 0, nil, &listSize) == noErr, listSize > 0 else { return nil }
        let count = Int(listSize) / MemoryLayout<AudioObjectID>.size
        var processObjects = [AudioObjectID](repeating: 0, count: max(0, count))
        guard AudioObjectGetPropertyData(systemObject, &listAddress, 0, nil, &listSize, &processObjects) == noErr else { return nil }

        var candidates: [NSRunningApplication] = []
        let myPID = ProcessInfo.processInfo.processIdentifier
        for processObject in processObjects {
            var pidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var processPID: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(processObject, &pidAddress, 0, nil, &pidSize, &processPID) == noErr else { continue }
            if processPID == myPID { continue }

            // Prefer processes that CoreAudio reports as running, when available.
            var isRunning: UInt32 = 1
            var runningAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunning,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(processObject, &runningAddress, 0, nil, &runningSize, &isRunning) != noErr {
                isRunning = 1
            }
            guard isRunning != 0 else { continue }

            guard let app = NSRunningApplication(processIdentifier: processPID) else { continue }
            let bundleID = app.bundleIdentifier ?? ""
            if bundleID == Bundle.main.bundleIdentifier { continue }
            // Skip obvious non-user audio system processes.
            if bundleID.hasPrefix("com.apple.audio.") || bundleID == "com.apple.coreaudiod" { continue }
            if app.activationPolicy == .prohibited && app.localizedName == nil { continue }
            if !candidates.contains(where: { $0.processIdentifier == app.processIdentifier }) {
                candidates.append(app)
            }
        }

        if candidates.isEmpty { return nil }
        // Prefer frontmost user app, then regular apps, then any.
        if let frontmost = candidates.first(where: { $0.isActive && $0.activationPolicy == .regular }) { return frontmost }
        if let regular = candidates.first(where: { $0.activationPolicy == .regular }) { return regular }
        return candidates.first
    }

    private static func audioActivityDetail(for appName: String, bundleID: String?) -> String {
        let bid = (bundleID ?? "").lowercased()
        let name = appName.lowercased()
        let callHints = ["zoom", "teams", "facetime", "discord", "slack", "webex", "meet", "whatsapp", "telegram", "skype"]
        if callHints.contains(where: { bid.contains($0) || name.contains($0) }) {
            return "Audio aktif (media/panggilan)"
        }
        let browserHints = ["safari", "chrome", "arc", "firefox", "brave", "edge", "opera"]
        if browserHints.contains(where: { bid.contains($0) || name.contains($0) }) {
            return "Audio dari browser"
        }
        return "Audio sedang diputar"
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
