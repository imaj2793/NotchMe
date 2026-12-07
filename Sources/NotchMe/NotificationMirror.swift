import AppKit
import ApplicationServices
import Foundation

struct MirroredNotification: Identifiable {
    let id: String
    let appName: String
    let appIcon: NSImage?
    let title: String
    let message: String
}

/// macOS has no public API that lets one app subscribe to another app's
/// notifications. This opt-in reader mirrors visible Notification Center
/// banners through Accessibility; it never reads the notification database.
@MainActor
final class NotificationMirror {
    var onNotification: ((MirroredNotification) -> Void)?
    private var timer: Timer?
    private var previousIDs = Set<String>()
    private var hasShownAccessPrompt = false

    var hasAccessibilityAccess: Bool {
        if AXIsProcessTrustedWithOptions(nil) { return true }
        guard let process = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first else { return false }
        let root = AXUIElementCreateApplication(process.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.35)
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &value) == .success
    }

    func requestAccessibilityAccess() {
        Self.requestSystemAccessibilityAccess()
        hasShownAccessPrompt = true
    }

    static func requestSystemAccessibilityAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    func start() {
        guard timer == nil else { return }
        if !hasAccessibilityAccess, !hasShownAccessPrompt {
            requestAccessibilityAccess()
        }
        scan()
        timer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        previousIDs.removeAll()
    }

    private func scan() {
        // Don't gate reads on the trust helper's cached result. macOS can keep
        // that result stale after a user flips the switch; the AX request below
        // is the source of truth and safely fails if this process is not allowed.
        let applications = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui")
        guard let application = applications.first else {
            previousIDs.removeAll()
            return
        }

        let root = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.35)
        guard let windows = attribute(kAXWindowsAttribute as CFString, from: root) as? [AXUIElement] else { return }

        var cards: [MirroredNotification] = []
        for window in windows {
            collectBanners(in: window, into: &cards, depth: 0)
        }

        let currentIDs = Set(cards.map(\.id))
        for card in cards where !previousIDs.contains(card.id) {
            onNotification?(card)
        }
        previousIDs = currentIDs
    }

    private func collectBanners(in element: AXUIElement, into cards: inout [MirroredNotification], depth: Int) {
        guard depth < 12 else { return }
        if stringAttribute(kAXSubroleAttribute as CFString, from: element) == "AXNotificationCenterBanner",
           let card = makeCard(from: element) {
            cards.append(card)
            return
        }
        guard let children = attribute(kAXChildrenAttribute as CFString, from: element) as? [AXUIElement] else { return }
        for child in children {
            collectBanners(in: child, into: &cards, depth: depth + 1)
        }
    }

    private func makeCard(from banner: AXUIElement) -> MirroredNotification? {
        var keyedTitle: String?
        var keyedMessage: String?
        var appCandidates: [String] = []
        var bundleIDCandidate: String?
        var values: [String] = []
        collectText(in: banner, title: &keyedTitle, message: &keyedMessage, appCandidates: &appCandidates,
                    bundleID: &bundleIDCandidate, values: &values, depth: 0)

        let title = (keyedTitle ?? values.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let message = (keyedMessage ?? values.dropFirst().first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty || !message.isEmpty else { return nil }
        if let description = stringAttribute(kAXDescriptionAttribute as CFString, from: banner),
           let source = appName(inBannerDescription: description, title: title, message: message) {
            appCandidates.insert(source, at: 0)
        }
        let identity = resolveApplication(candidates: appCandidates, bundleIdentifier: bundleIDCandidate)
        let appName = identity.name
        let signature = [appName, title, message].joined(separator: "\u{1f}")
        return MirroredNotification(id: signature, appName: appName, appIcon: identity.icon, title: title.isEmpty ? appName : title,
                                    message: message.isEmpty ? "Notifikasi baru" : message)
    }

    /// On current macOS versions the banner's AXDescription contains the
    /// source app followed by its title, subtitle, and body. Pull the leading
    /// app label from that description when no explicit app node is exposed.
    private func appName(inBannerDescription description: String, title: String, message: String) -> String? {
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let knownNames = ["WhatsApp", "Messages", "Mail", "Telegram", "Slack", "Discord",
                          "Microsoft Teams", "Google Chrome", "Safari", "Calendar", "Reminders",
                          "Notion", "Spotify"] + NSWorkspace.shared.runningApplications.compactMap(\.localizedName)
        if let matchedName = knownNames.sorted(by: { $0.count > $1.count }).first(where: { name in
            guard text.localizedCaseInsensitiveCompare(name) != .orderedSame else { return false }
            guard text.lowercased().hasPrefix(name.lowercased()) else { return false }
            let rest = text.dropFirst(name.count)
            return rest.first.map { $0.isWhitespace || $0 == "," || $0 == ":" || $0 == "—" } ?? false
        }) {
            return matchedName
        }

        for anchor in [title, message].filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
            guard let range = text.range(of: anchor, options: [.caseInsensitive]) else { continue }
            let prefix = String(text[..<range.lowerBound])
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",:—-")))
            if !prefix.isEmpty, normalize(prefix) != normalize(title), normalize(prefix) != normalize(message) { return prefix }
        }

        // Some macOS builds delimit the source and content with commas.
        if let first = text.split(separator: ",", maxSplits: 1).first {
            let source = first.trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty && normalize(source) != normalize(title) { return source }
        }
        return nil
    }

    private func resolveApplication(candidates: [String], bundleIdentifier: String?) -> (name: String, icon: NSImage?) {
        let apps = NSWorkspace.shared.runningApplications
        let knownApps: [(name: String, bundleID: String, aliases: [String])] = [
            ("WhatsApp", "net.whatsapp.WhatsApp", ["whatsapp"]),
            ("Messages", "com.apple.MobileSMS", ["messages", "imessage"]),
            ("Mail", "com.apple.mail", ["mail"]),
            ("Telegram", "ru.keepcoder.Telegram", ["telegram"]),
            ("Slack", "com.tinyspeck.slackmacgap", ["slack"]),
            ("Discord", "com.hnc.Discord", ["discord"]),
            ("Microsoft Teams", "com.microsoft.teams2", ["microsoft teams", "teams"]),
            ("Google Chrome", "com.google.Chrome", ["google chrome", "chrome"]),
            ("Safari", "com.apple.Safari", ["safari"]),
            ("Calendar", "com.apple.iCal", ["calendar"]),
            ("Reminders", "com.apple.reminders", ["reminders"]),
            ("Notion", "notion.id", ["notion"]),
            ("Spotify", "com.spotify.client", ["spotify"])
        ]

        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            let app = apps.first { $0.bundleIdentifier == bundleIdentifier }
            let name = app?.localizedName ?? knownApps.first { $0.bundleID == bundleIdentifier }?.name
            let icon = app?.icon ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier).map { NSWorkspace.shared.icon(forFile: $0.path) }
            if let name { return (name, icon) }
        }

        for candidate in candidates {
            let candidateKey = normalize(candidate)
            guard !candidateKey.isEmpty else { continue }
            if let known = knownApps.first(where: { app in app.aliases.contains(where: { candidateKey == normalize($0) }) }) {
                let app = apps.first { $0.bundleIdentifier == known.bundleID }
                let icon = app?.icon ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: known.bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
                return (known.name, icon)
            }
            if let app = apps.first(where: { candidateKey == normalize($0.localizedName ?? "") }),
               let name = app.localizedName {
                return (name, app.icon)
            }
        }
        return ("Notifikasi", NSImage(systemSymbolName: "bell.badge.fill", accessibilityDescription: "Notifikasi"))
    }

    private func normalize(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .filter { $0.isLetter || $0.isNumber }
    }

    private func collectText(
        in element: AXUIElement,
        title: inout String?,
        message: inout String?,
        appCandidates: inout [String],
        bundleID: inout String?,
        values: inout [String],
        depth: Int
    ) {
        guard depth < 12 else { return }
        let identifier = stringAttribute(kAXIdentifierAttribute as CFString, from: element)?.lowercased() ?? ""
        let role = stringAttribute(kAXRoleAttribute as CFString, from: element) ?? ""
        let roleDescription = stringAttribute(kAXRoleDescriptionAttribute as CFString, from: element)?.lowercased() ?? ""
        let candidates = [
            stringAttribute(kAXTitleAttribute as CFString, from: element),
            stringAttribute(kAXValueAttribute as CFString, from: element),
            stringAttribute(kAXDescriptionAttribute as CFString, from: element),
            stringAttribute(kAXHelpAttribute as CFString, from: element)
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if identifier.contains("title"), title == nil { title = candidates.first }
        else if (identifier.contains("body") || identifier.contains("message")), message == nil { message = candidates.first }
        if (identifier.contains("bundle") || identifier.contains("applicationidentifier")), bundleID == nil {
            bundleID = (candidates + [identifier]).first(where: { $0.contains(".") && !$0.contains(" ") })
        }
        if identifier.contains("app") || identifier.contains("source") || role == (kAXImageRole as String)
            || roleDescription.contains("app icon") || roleDescription.contains("application icon") {
            for candidate in candidates where !appCandidates.contains(candidate) { appCandidates.append(candidate) }
            if identifier.contains("."), !appCandidates.contains(identifier) { appCandidates.append(identifier) }
            if bundleID == nil, let dotted = (candidates + [identifier]).first(where: { $0.contains(".") && !$0.contains(" ") }) {
                bundleID = dotted
            }
        }
        if role == (kAXStaticTextRole as String) || role == (kAXTextFieldRole as String) {
            for candidate in candidates where !values.contains(candidate) { values.append(candidate) }
        }

        guard let children = attribute(kAXChildrenAttribute as CFString, from: element) as? [AXUIElement] else { return }
        for child in children {
            collectText(in: child, title: &title, message: &message, appCandidates: &appCandidates,
                        bundleID: &bundleID, values: &values, depth: depth + 1)
        }
    }

    private func stringAttribute(_ name: CFString, from element: AXUIElement) -> String? {
        guard let value = attribute(name, from: element) else { return nil }
        return value as? String
    }

    private func attribute(_ name: CFString, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
        return value
    }
}
