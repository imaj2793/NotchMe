import AppKit
import ApplicationServices
import CoreGraphics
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
        var preferredIcon: NSImage?
        var fallbackIcon: NSImage?
        collectText(in: banner, title: &keyedTitle, message: &keyedMessage, appCandidates: &appCandidates,
                    bundleID: &bundleIDCandidate, values: &values, preferredIcon: &preferredIcon, fallbackIcon: &fallbackIcon, depth: 0)

        let title = (keyedTitle ?? values.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let message = (keyedMessage ?? values.dropFirst().first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty || !message.isEmpty else { return nil }
        if let description = stringAttribute(kAXDescriptionAttribute as CFString, from: banner),
           let source = appName(inBannerDescription: description, title: title, message: message) {
            appCandidates.insert(source, at: 0)
        }
        let identity = resolveApplication(candidates: appCandidates, bundleIdentifier: bundleIDCandidate)
        let appName = identity.name
        let icon = identity.icon ?? preferredIcon ?? fallbackIcon ?? NSImage(systemSymbolName: "app.fill", accessibilityDescription: appName)
        let signature = [appName, title, message].joined(separator: "\u{1f}")
        return MirroredNotification(id: signature, appName: appName, appIcon: icon, title: title.isEmpty ? appName : title,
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
        let knownApps: [(name: String, bundleIDs: [String], aliases: [String])] = [
            ("WhatsApp", ["net.whatsapp.WhatsApp"], ["whatsapp"]),
            ("Messages", ["com.apple.MobileSMS", "com.apple.iChat"], ["messages", "imessage", "pesan"]),
            ("Mail", ["com.apple.mail"], ["mail"]),
            ("Telegram", ["ru.keepcoder.Telegram", "org.telegram.desktop"], ["telegram"]),
            ("Slack", ["com.tinyspeck.slackmacgap"], ["slack"]),
            ("Discord", ["com.hnc.Discord"], ["discord"]),
            ("Microsoft Teams", ["com.microsoft.teams2", "com.microsoft.teams"], ["microsoft teams", "teams"]),
            ("Google Chrome", ["com.google.Chrome"], ["google chrome", "chrome"]),
            ("Safari", ["com.apple.Safari"], ["safari"]),
            ("Calendar", ["com.apple.iCal"], ["calendar", "kalender"]),
            ("Reminders", ["com.apple.reminders"], ["reminders", "pengingat"]),
            ("Notion", ["notion.id"], ["notion"]),
            ("Spotify", ["com.spotify.client"], ["spotify"])
        ]

        func iconForBundleIDs(_ bundleIDs: [String]) -> NSImage? {
            for bundleID in bundleIDs {
                if let running = apps.first(where: { $0.bundleIdentifier == bundleID }), let icon = running.icon {
                    return icon
                }
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                    let icon = NSWorkspace.shared.icon(forFile: url.path)
                    if icon.isValid { return icon }
                }
            }
            return nil
        }

        func iconForAppName(_ name: String) -> NSImage? {
            let key = normalize(name)
            guard !key.isEmpty else { return nil }
            if let running = apps.first(where: { normalize($0.localizedName ?? "") == key || normalize($0.localizedName ?? "").contains(key) || key.contains(normalize($0.localizedName ?? "")) }),
               let icon = running.icon {
                return icon
            }
            // Fallback: resolve common app names via bundle-id hints from running apps/known aliases only.
            // (Avoid deprecated fullPath(forApplication:) on newer macOS.)
            return nil
        }

        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            if let known = knownApps.first(where: { $0.bundleIDs.contains(bundleIdentifier) }) {
                let icon = iconForBundleIDs(known.bundleIDs) ?? iconForAppName(known.name)
                return (known.name, icon ?? NSImage(systemSymbolName: "app.fill", accessibilityDescription: known.name))
            }
            let running = apps.first(where: { $0.bundleIdentifier == bundleIdentifier })
            let name = running?.localizedName
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)?.deletingPathExtension().lastPathComponent
            let icon = running?.icon ?? iconForBundleIDs([bundleIdentifier]) ?? (name.flatMap { iconForAppName($0) })
            if let name, !name.isEmpty { return (name, icon) }
        }

        for candidate in candidates {
            let candidateKey = normalize(candidate)
            guard !candidateKey.isEmpty else { continue }

            if let known = knownApps.first(where: { app in
                app.aliases.contains(where: { candidateKey == normalize($0) || candidateKey.contains(normalize($0)) || normalize($0).contains(candidateKey) })
                    || candidateKey == normalize(app.name)
            }) {
                let icon = iconForBundleIDs(known.bundleIDs) ?? iconForAppName(known.name) ?? iconForAppName(candidate)
                return (known.name, icon ?? NSImage(systemSymbolName: "app.fill", accessibilityDescription: known.name))
            }

            if let app = apps.first(where: {
                let nameKey = normalize($0.localizedName ?? "")
                return !nameKey.isEmpty && (candidateKey == nameKey || candidateKey.contains(nameKey) || nameKey.contains(candidateKey))
            }), let name = app.localizedName {
                return (name, app.icon ?? iconForAppName(name))
            }

            if let icon = iconForAppName(candidate) {
                return (candidate, icon)
            }
        }

        // Last resort: if we saw a plausible source label, show it with a generic app icon.
        if let source = candidates.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return (source, iconForAppName(source) ?? NSImage(systemSymbolName: "app.fill", accessibilityDescription: source))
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
        preferredIcon: inout NSImage?,
        fallbackIcon: inout NSImage?,
        depth: Int
    ) {
        guard depth < 12 else { return }
        let identifier = stringAttribute(kAXIdentifierAttribute as CFString, from: element)?.lowercased() ?? ""
        let role = stringAttribute(kAXRoleAttribute as CFString, from: element) ?? ""
        let roleDescription = stringAttribute(kAXRoleDescriptionAttribute as CFString, from: element)?.lowercased() ?? ""
        let subrole = stringAttribute(kAXSubroleAttribute as CFString, from: element)?.lowercased() ?? ""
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
        let looksLikeAppSource = identifier.contains("app") || identifier.contains("source") || identifier.contains("bundle")
            || roleDescription.contains("app icon") || roleDescription.contains("application icon")
            || subrole.contains("app")
        if looksLikeAppSource || role == (kAXImageRole as String) {
            for candidate in candidates where !appCandidates.contains(candidate) { appCandidates.append(candidate) }
            if identifier.contains("."), !appCandidates.contains(identifier) { appCandidates.append(identifier) }
            if bundleID == nil, let dotted = (candidates + [identifier]).first(where: { $0.contains(".") && !$0.contains(" ") }) {
                bundleID = dotted
            }
        }
        if role == (kAXImageRole as String) {
            let image = imageAttribute(from: element)
            if let image {
                let isLikelyAppIcon = looksLikeAppSource
                    || roleDescription.contains("icon")
                    || identifier.contains("icon")
                let isLikelyAvatar = identifier.contains("avatar") || identifier.contains("contact") || identifier.contains("profile")
                    || roleDescription.contains("avatar")
                if isLikelyAppIcon && !isLikelyAvatar {
                    if preferredIcon == nil { preferredIcon = image }
                } else if fallbackIcon == nil {
                    fallbackIcon = image
                }
            }
        }
        if role == (kAXStaticTextRole as String) || role == (kAXTextFieldRole as String) {
            for candidate in candidates where !values.contains(candidate) { values.append(candidate) }
        }

        guard let children = attribute(kAXChildrenAttribute as CFString, from: element) as? [AXUIElement] else { return }
        for child in children {
            collectText(in: child, title: &title, message: &message, appCandidates: &appCandidates,
                        bundleID: &bundleID, values: &values, preferredIcon: &preferredIcon, fallbackIcon: &fallbackIcon, depth: depth + 1)
        }
    }

    private func imageAttribute(from element: AXUIElement) -> NSImage? {
        guard let value = attribute(kAXValueAttribute as CFString, from: element) else { return nil }
        let typeID = CFGetTypeID(value)
        if typeID == CGImage.typeID {
            let cgImage = value as! CGImage
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }
        return (value as AnyObject) as? NSImage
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
