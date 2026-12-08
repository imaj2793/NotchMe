import AppKit
import ApplicationServices
import Carbon.HIToolbox
import SwiftUI
import QuartzCore
import QuickLookUI
import UniformTypeIdentifiers
@preconcurrency import AVFoundation
import EventKit
import ServiceManagement

private enum PanelMotion {
    static let duration = 0.32
    static let animation = Animation.easeOut(duration: duration)
}

@main
struct NotchMeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            SettingsView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published var isExpanded = false
    @Published var isPinned = false
    @Published private(set) var isMediaActivityActive = false
    @Published private(set) var pillSize = NSSize(width: 190, height: 38)
    @Published private(set) var hasNotch = false
    @Published private(set) var activeNotification: MirroredNotification?
    @Published private(set) var notchTopInset: CGFloat = 0
    @Published private(set) var isCompactBezel = true
    @Published private(set) var panelContentSize = NSSize(width: 190, height: 38)
    @Published private(set) var uiScale: CGFloat = 1
    @Published private(set) var externalDropID = UUID()
    @Published private(set) var externalDropPayload: TrayDropPayload?
    @Published private(set) var isExternalDragTargeted = false
    private var panel: NotchMePanel?
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var toggleHotKey: GlobalHotKey?
    private var clickOutsideMonitor: Any?
    private var globalDragMonitor: Any?
    private var globalDragEndMonitor: Any?
    private var hoverWorkItem: DispatchWorkItem?
    private var collapseWorkItem: DispatchWorkItem?
    private var screenObserver: NSObjectProtocol?
    private var preferencesObserver: NSObjectProtocol?
    private var selectedScreen: NSScreen?
    private let notificationMirror = NotificationMirror()
    private var notificationDismissWorkItem: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        UserDefaults.standard.register(defaults: [
            "notchme.hoverDelayMs": 200,
            "notchme.displayName": "Automatic",
            "notchme.position.horizontal": 0.0,
            "notchme.position.vertical": 0.0,
            "notchme.position.scale": 1.0,
            "notchme.position.island.horizontal": 0.0,
            "notchme.position.island.vertical": 0.0,
            "notchme.position.island.scale": 1.0,
            "notchme.appearance.style": "bezel",
            "notchme.appearance.glass": false,
            "notchme.module.media": true,
            "notchme.module.tray": true,
            "notchme.module.mirror": true,
            "notchme.module.calendar": true,
            "notchme.module.notes": true,
            "notchme.module.tasks": true,
            "notchme.module.stopwatch": true,
            "notchme.notifications.enabled": true
        ])

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "NotchMe")
        statusItem.button?.toolTip = "NotchMe — buka panel notch"
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Buka NotchMe", action: #selector(showNook), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Pengaturan…", action: #selector(showSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Keluar dari NotchMe", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
        self.statusItem = statusItem

        let panel = NotchMePanel(
            contentRect: NSRect(x: 0, y: 0, width: 190, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        // NSPanel.isFloatingPanel resets the level; set the notch level after it.
        panel.level = .statusBar
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .utilityWindow
        let hosting = NotchDropHostingView(rootView: NotchView(controller: self))
        hosting.onDragEntered = { [weak self] in
            self?.handleExternalDragEntered()
        }
        hosting.onDragExited = { [weak self] in
            self?.handleExternalDragExited()
        }
        hosting.onPerformDrag = { [weak self] pasteboard in
            self?.handleExternalDrop(pasteboard) ?? false
        }
        panel.contentView = hosting
        self.panel = panel
        positionPanel()
        panel.orderFrontRegardless()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.positionPanel() }
        }
        preferencesObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.positionPanel()
                self?.updateNotificationMonitoring()
            }
        }

        notificationMirror.onNotification = { [weak self] notification in
            self?.presentNotification(notification)
        }
        updateNotificationMonitoring()

        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isExpanded, !self.isPinned, let panel = self.panel else { return }
                if !panel.frame.contains(NSEvent.mouseLocation) {
                    self.setExpanded(false)
                }
            }
        }

        // The collapsed notch window sits exactly under the hardware cutout, so
        // drag events from Finder often never reach it. Watch dragging globally
        // and open the notch as soon as a drag approaches the top center.
        globalDragMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDragged]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.expandForApproachingDrag(at: NSEvent.mouseLocation)
            }
        }
        globalDragEndMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isExternalDragTargeted = false
            }
        }

        toggleHotKey = GlobalHotKey(
            keyCode: UInt32(kVK_ANSI_N),
            modifiers: UInt32(cmdKey | optionKey)
        ) { [weak self] in
            guard let self else { return }
            if self.isExpanded {
                self.setExpanded(false)
            } else {
                self.setExpanded(true)
                self.panel?.orderFrontRegardless()
            }
        }
        if toggleHotKey == nil {
            NSLog("NotchMe: shortcut ⌥⌘N could not be registered (it may be in use).")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let clickOutsideMonitor {
            NSEvent.removeMonitor(clickOutsideMonitor)
            self.clickOutsideMonitor = nil
        }
        if let globalDragMonitor {
            NSEvent.removeMonitor(globalDragMonitor)
            self.globalDragMonitor = nil
        }
        if let globalDragEndMonitor {
            NSEvent.removeMonitor(globalDragEndMonitor)
            self.globalDragEndMonitor = nil
        }
        toggleHotKey = nil
    }

    func setExpanded(_ expanded: Bool) {
        hoverWorkItem?.cancel()
        collapseWorkItem?.cancel()
        guard isExpanded != expanded else { return }
        withAnimation(PanelMotion.animation) {
            isExpanded = expanded
        }
        if !expanded { isPinned = false }
        positionPanel(animateFrame: true)
    }

    func setCompactBezel(_ compact: Bool) {
        guard isCompactBezel != compact else { return }
        isCompactBezel = compact
        guard isExpanded else { return }
        // `.onChange` can run while SwiftUI is arranging the content. Defer the
        // panel resize until that layout pass finishes to avoid AppKit recursion.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isExpanded else { return }
            self.positionPanel()
        }
    }

    func setMediaActivityActive(_ active: Bool) {
        guard isMediaActivityActive != active else { return }
        isMediaActivityActive = active
        if !isExpanded { positionPanel() }
    }

    private func updateNotificationMonitoring() {
        if UserDefaults.standard.bool(forKey: "notchme.notifications.enabled") {
            notificationMirror.start()
        } else {
            notificationMirror.stop()
            notificationDismissWorkItem?.cancel()
            activeNotification = nil
            if !isExpanded { positionPanel() }
        }
    }

    func requestNotificationAccess() {
        notificationMirror.requestAccessibilityAccess()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.updateNotificationMonitoring()
        }
    }

    private func presentNotification(_ notification: MirroredNotification) {
        guard UserDefaults.standard.bool(forKey: "notchme.notifications.enabled") else { return }
        notificationDismissWorkItem?.cancel()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
            activeNotification = notification
        }
        if !isExpanded { positionPanel() }

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.activeNotification?.id == notification.id else { return }
            withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
                self.activeNotification = nil
            }
            if !self.isExpanded { self.positionPanel() }
        }
        notificationDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.5, execute: work)
    }

    func pointerEntered() {
        collapseWorkItem?.cancel()
        guard !isExpanded else { return }
        let work = DispatchWorkItem { [weak self] in self?.setExpanded(true) }
        hoverWorkItem = work
        let delay = UserDefaults.standard.double(forKey: "notchme.hoverDelayMs") / 1000
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, delay), execute: work)
    }

    func pointerExited() {
        hoverWorkItem?.cancel()
        guard isExpanded, !isPinned else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isExpanded, !self.isPinned,
                  let panel = self.panel,
                  !panel.frame.contains(NSEvent.mouseLocation) else { return }
            self.setExpanded(false)
        }
        collapseWorkItem = work
        let delay = UserDefaults.standard.double(forKey: "notchme.hoverDelayMs") / 1000
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, delay), execute: work)
    }

    func handleExternalDragEntered() {
        isExternalDragTargeted = true
        setExpanded(true)
    }

    private func expandForApproachingDrag(at point: NSPoint) {
        guard !isExpanded else { return }
        guard NSEvent.pressedMouseButtons != 0 else { return }
        let screen = NSScreen.screens.first(where: { $0.frame.contains(point) })
            ?? selectedScreen
            ?? NSScreen.main
        guard let screen else { return }
        let frame = screen.frame
        let detected = Self.notchGap(on: screen)
        let centerX = detected?.midX ?? frame.midX
        let hotWidth = max(320, (detected?.width ?? 200) + 160)
        let hotZone = CGRect(
            x: centerX - hotWidth / 2,
            y: frame.maxY - 100,
            width: hotWidth,
            height: 100
        )
        guard hotZone.contains(point) else { return }
        handleExternalDragEntered()
        panel?.orderFrontRegardless()
    }

    func handleExternalDragExited() {
        isExternalDragTargeted = false
    }

    func handleExternalDrop(_ pasteboard: NSPasteboard) -> Bool {
        let payload = trayPayload(from: pasteboard)
        guard payload.hasItems else { return false }
        externalDropPayload = payload
        externalDropID = UUID()
        isExternalDragTargeted = false
        setExpanded(true)
        return true
    }

    private func trayPayload(from pasteboard: NSPasteboard) -> TrayDropPayload {
        var payload = TrayDropPayload()
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) ?? []
        for object in objects {
            guard let url = object as? URL else { continue }
            if url.isFileURL {
                payload.fileURLs.append(url.standardizedFileURL)
            } else if let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"), url.host != nil {
                payload.links.append(url)
            }
        }
        // Only fall back to plain text when the drag didn't already provide URLs,
        // otherwise a file URL would also be inserted as a text item.
        if payload.fileURLs.isEmpty && payload.links.isEmpty {
            let strings = pasteboard.readObjects(forClasses: [NSString.self], options: nil) ?? []
            for object in strings {
                guard let text = object as? String else { continue }
                payload.texts.append(text)
            }
        }
        return payload
    }

    @objc private func showNook() {
        setExpanded(true)
        panel?.orderFrontRegardless()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    @objc private func showSettings() {
        openSettings()
    }

    func openSettings() {
        let window: NSWindow
        if let settingsWindow {
            window = settingsWindow
        } else {
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Pengaturan NotchMe"
            window.contentViewController = NSHostingController(rootView: SettingsView())
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 680, height: 460)
            window.center()
            settingsWindow = window
        }

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func positionPanel(animateFrame: Bool = false) {
        guard let panel else { return }
        let screens = NSScreen.screens
        let screenWithNotch = screens.first(where: { Self.notchGap(on: $0) != nil })
        let preferredDisplay = UserDefaults.standard.string(forKey: "notchme.displayName") ?? "Automatic"
        let configuredScreen = screens.first(where: { $0.localizedName == preferredDisplay })
        let pointerScreen = screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
        let screen = configuredScreen ?? screenWithNotch ?? selectedScreen.flatMap { old in screens.first(where: { $0 === old }) }
            ?? NSScreen.main ?? pointerScreen ?? screens.first
        guard let screen else { return }
        selectedScreen = screen

        let detected = Self.notchGap(on: screen)
        hasNotch = detected != nil
        notchTopInset = hasNotch ? screen.safeAreaInsets.top : 0
        let appearance = UserDefaults.standard.string(forKey: "notchme.appearance.style") ?? "bezel"
        let isIsland = appearance == "island"
        let standardCollapsed = (!isIsland)
            ? (detected.map { NSSize(width: $0.width, height: max(32, screen.safeAreaInsets.top)) } ?? NSSize(width: 190, height: 38))
            : NSSize(width: 220, height: 38)
        let collapsed: NSSize
        if activeNotification != nil {
            collapsed = NSSize(width: 410, height: (isIsland ? 0 : notchTopInset) + 94)
        } else if isMediaActivityActive, (detected != nil || isIsland) {
            // Match the bezel media activity pill for both modes.
            let baseWidth = detected?.width ?? 210
            collapsed = NSSize(width: baseWidth + 140, height: (isIsland ? 0 : notchTopInset) + 48)
        } else {
            collapsed = standardCollapsed
        }
        pillSize = collapsed
        let contentSize: NSSize
        if isExpanded {
            // Use the same compact nook design for both modes (bezel is perfect; island matches it).
            let compact = isCompactBezel || isIsland
            let expandedWidth: CGFloat = compact ? 570 : 430
            let expandedHeight: CGFloat = (compact ? 178 : 390) + (isIsland ? 0 : notchTopInset)
            contentSize = NSSize(width: expandedWidth, height: expandedHeight)
        } else {
            contentSize = collapsed
        }
        let scaleKey = isIsland ? "notchme.position.island.scale" : "notchme.position.scale"
        let horizontalKey = isIsland ? "notchme.position.island.horizontal" : "notchme.position.horizontal"
        let verticalKey = isIsland ? "notchme.position.island.vertical" : "notchme.position.vertical"
        let scale = CGFloat(min(1.4, max(0.7, UserDefaults.standard.double(forKey: scaleKey))))
        panelContentSize = contentSize
        uiScale = scale
        let size = NSSize(width: contentSize.width * scale, height: contentSize.height * scale)
        let screenFrame = screen.frame
        let centerX = detected?.midX ?? screenFrame.midX
        let topGap: CGFloat = isIsland ? 24 : 0
        let horizontalOffset = CGFloat(UserDefaults.standard.double(forKey: horizontalKey))
        let verticalOffset = CGFloat(UserDefaults.standard.double(forKey: verticalKey))
        let origin = NSPoint(
            x: centerX - size.width / 2 + horizontalOffset,
            y: screenFrame.maxY - size.height - topGap - verticalOffset
        )
        let frame = NSRect(origin: origin, size: size)
        if animateFrame {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = PanelMotion.duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }

    private static func notchGap(on screen: NSScreen) -> NSRect? {
        let geometry = NotchMeGeometry.forScreen(screen)
        guard geometry.hasHardwareNotch else { return nil }
        return geometry.notchFrame
    }
}

private enum NookSection: String, CaseIterable, Identifiable {
    case home = "Nook"
    case media = "Media"
    case mirror = "Mirror"
    case calendar = "Calendar"
    case notes = "Notes"
    case tasks = "To-dos"
    case stopwatch = "Stopwatch"
    case tray = "Tray"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .home: "square.grid.2x2.fill"
        case .media: "play.fill"
        case .mirror: "video.fill"
        case .calendar: "calendar"
        case .notes: "note.text"
        case .tasks: "checklist"
        case .stopwatch: "stopwatch"
        case .tray: "tray"
        }
    }
}

private struct AirDropMark: View {
    var body: some View {
        ZStack {
            Circle()
                .fill(Color(red: 0.20, green: 0.57, blue: 0.98))
            Circle()
                .strokeBorder(.white, lineWidth: 1)
                .padding(3.2)
                .mask {
                    VStack(spacing: 0) {
                        Color.clear
                            .frame(height: 8)
                        Rectangle()
                            .fill(.black)
                    }
                }
            Image(systemName: "person.fill")
                .font(.system(size: 5.5, weight: .bold))
                .foregroundStyle(.white)
                .offset(y: 2)
        }
    }
}

struct NotchView: View {
    @ObservedObject var controller: AppDelegate
    @StateObject private var media = MediaManager()
    @StateObject private var audioVisualizer = AudioTapMonitor()
    @StateObject private var tray = TrayManager()
    @StateObject private var camera = CameraManager()
    @StateObject private var calendar = CalendarManager()
    @AppStorage("notchme.notes") private var notes = ""
    @AppStorage("notchme.tasks") private var savedTasks = ""
    @AppStorage("notchme.media.player") private var selectedPlayer = "Auto"
    @AppStorage("notchme.appearance.style") private var appearanceStyle = "bezel"
    @AppStorage("notchme.appearance.glass") private var glassAppearance = false
    @AppStorage("notchme.module.media") private var mediaEnabled = true
    @AppStorage("notchme.module.tray") private var trayEnabled = true
    @AppStorage("notchme.module.mirror") private var mirrorEnabled = true
    @AppStorage("notchme.module.calendar") private var calendarEnabled = true
    @AppStorage("notchme.module.notes") private var notesEnabled = true
    @AppStorage("notchme.module.tasks") private var tasksEnabled = true
    @AppStorage("notchme.module.stopwatch") private var stopwatchEnabled = true
    @State private var section: NookSection = .home
    @State private var newTask = ""
    @FocusState private var isTaskFieldFocused: Bool
    @State private var stopwatchElapsed: TimeInterval = 0
    @State private var stopwatchStartedAt: Date?
    @State private var stopwatchLaps: [TimeInterval] = []
    @State private var clipboardText = ""
    @State private var scrubPosition: Double?
    @State private var isDropTargeted = false
    @State private var showLyrics = false

    private var tasks: [String] {
        savedTasks.split(separator: "\n").map(String.init)
    }

    private var visibleSections: [NookSection] {
        NookSection.allCases.filter { item in
            switch item {
            case .home: true
            case .media: mediaEnabled
            case .mirror: mirrorEnabled
            case .calendar: calendarEnabled
            case .notes: notesEnabled
            case .tasks: tasksEnabled
            case .stopwatch: stopwatchEnabled
            case .tray: trayEnabled
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if controller.isExpanded {
                Group {
                    if appearanceStyle == "island" {
                        // Match the bezel "perfect" compact nook design for island mode too.
                        islandExpandedNook
                    } else {
                        bezelExpandedNook
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            } else {
                notchPill
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(width: controller.panelContentSize.width, height: controller.panelContentSize.height, alignment: .top)
        .scaleEffect(controller.uiScale, anchor: .top)
        .onHover { inside in
            if inside { controller.pointerEntered() }
            else { controller.pointerExited() }
        }
        .task(id: section) {
            switch section {
            case .media:
                // Keep media state fresh while in media tab (both modes).
                while !Task.isCancelled {
                    await media.refresh(player: selectedPlayer)
                    controller.setMediaActivityActive(media.snapshot?.isPlaying == true)
                    try? await Task.sleep(for: .milliseconds(700))
                }
            case .calendar:
                await calendar.loadUpcomingEvents()
            case .mirror:
                if controller.isExpanded { await camera.start() }
            default:
                break
            }
        }
        .task(id: "\(appearanceStyle)-\(selectedPlayer)") {
            // Always poll selected player so collapsed pill/activity works in both modes.
            while !Task.isCancelled {
                await media.refresh(player: selectedPlayer)
                controller.setMediaActivityActive(media.snapshot?.isPlaying == true)
                if media.snapshot?.isPlaying == true,
                   let bundleID = media.snapshot?.bundleID {
                    audioVisualizer.start(bundleID: bundleID)
                } else {
                    audioVisualizer.stop()
                }
                try? await Task.sleep(for: .milliseconds(1_000))
            }
        }
        .onChange(of: section) { newSection in
            controller.setCompactBezel(appearanceStyle == "bezel")
            if newSection != .mirror {
                camera.stop()
            }
        }
        .onChange(of: media.lyricTrackID) { _ in
            media.requestLyrics()
        }
        .onChange(of: showLyrics) { enabled in
            if enabled { media.requestLyrics() }
        }
        .onChange(of: appearanceStyle) { style in
            if style == "bezel" {
                section = .home
                controller.setCompactBezel(true)
            } else {
                audioVisualizer.stop()
                controller.setCompactBezel(false)
                if section == .mirror, controller.isExpanded {
                    Task { await camera.start() }
                }
            }
        }
        .onChange(of: controller.isExpanded) { expanded in
            if !expanded {
                camera.stop()
            } else if section == .mirror {
                Task { await camera.start() }
            }
        }
        .onChange(of: isDropTargeted) { targeted in
            // Auto-open Tray as soon as a dragged item hovers the notch area.
            if targeted {
                section = .tray
                controller.setExpanded(true)
            }
        }
        .onChange(of: controller.isExternalDragTargeted) { targeted in
            isDropTargeted = targeted
            if targeted {
                section = .tray
                controller.setExpanded(true)
            }
        }
        .onChange(of: controller.externalDropID) { _ in
            guard let payload = controller.externalDropPayload else { return }
            tray.receive(payload)
            section = .tray
            controller.setExpanded(true)
        }
        .onDrop(of: [UTType.fileURL.identifier, UTType.url.identifier, UTType.utf8PlainText.identifier], isTargeted: $isDropTargeted) { providers in
            guard !providers.isEmpty else { return false }
            tray.receive(providers)
            section = .tray
            controller.setExpanded(true)
            return true
        }
        .onDisappear { audioVisualizer.stop() }
    }

    private var notchPill: some View {
        Group {
            if let notification = controller.activeNotification {
                notificationPill(notification)
                    .padding(.top, appearanceStyle == "bezel" && controller.hasNotch ? controller.notchTopInset + 4 : 10)
                    .frame(width: controller.pillSize.width, height: controller.pillSize.height, alignment: .top)
                    .background {
                        if appearanceStyle == "bezel", controller.hasNotch {
                            NotchMeShape(topCornerRadius: 0, bottomCornerRadius: 25).fill(.black)
                        } else if appearanceStyle == "island" {
                            Capsule(style: .continuous)
                                .fill(Color.black.opacity(0.96))
                                .overlay(Capsule(style: .continuous).stroke(.white.opacity(0.12), lineWidth: 1))
                                .shadow(color: .black.opacity(0.35), radius: 12, y: 5)
                        } else {
                            RoundedRectangle(cornerRadius: 28, style: .continuous)
                                .fill(glassAppearance ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color.black.opacity(0.96)))
                                .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { controller.setExpanded(true) }
            } else if controller.isMediaActivityActive, let snapshot = media.snapshot,
                      ((appearanceStyle == "bezel" && controller.hasNotch) || appearanceStyle == "island") {
                // Use the same media-activity pill design as bezel for island mode.
                bezelActiveMediaPill(snapshot)
                    .padding(.top, appearanceStyle == "bezel" && controller.hasNotch ? controller.notchTopInset + 4 : 0)
                    .frame(width: controller.pillSize.width, height: controller.pillSize.height, alignment: .top)
                    .background {
                        if appearanceStyle == "island" {
                            Capsule(style: .continuous)
                                .fill(Color.black.opacity(0.96))
                                .overlay(Capsule(style: .continuous).stroke(.white.opacity(0.12), lineWidth: 1))
                                .shadow(color: .black.opacity(0.35), radius: 12, y: 5)
                        } else {
                            NotchMeShape(topCornerRadius: 0, bottomCornerRadius: 22)
                                .fill(.black)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { controller.setExpanded(true) }
            } else {
                HStack(spacing: 8) {
                    if appearanceStyle == "bezel", controller.hasNotch {
                        Color.clear
                    } else if let snapshot = media.snapshot {
                        Image(systemName: "music.note")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.78))
                        MarqueeText(text: snapshot.title, font: .system(size: 10, weight: .semibold), color: .white.opacity(0.9))
                            .frame(maxWidth: 120, alignment: .leading)
                        Spacer(minLength: 0)
                        MiniVisualizer(isPlaying: snapshot.isPlaying)
                    } else {
                        Image(systemName: "sparkle")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.8))
                        Text("NotchMe")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                    }
                }
                .padding(.horizontal, 12)
                .frame(width: controller.pillSize.width, height: controller.pillSize.height)
                .background {
                    if appearanceStyle == "bezel", controller.hasNotch {
                        Color.clear
                    } else if appearanceStyle == "island" {
                        Capsule(style: .continuous)
                            .fill(Color.black.opacity(0.94))
                            .overlay(Capsule(style: .continuous).stroke(.white.opacity(0.14), lineWidth: 1))
                    } else if controller.hasNotch {
                        NotchMeShape(topCornerRadius: 0, bottomCornerRadius: 12)
                            .fill(.black)
                    } else {
                        Capsule(style: .continuous).fill(.black.opacity(0.94))
                    }
                }
                .shadow(color: appearanceStyle == "island" ? .black.opacity(0.35) : .clear, radius: 12, y: 5)
                .contentShape(Rectangle())
                .onTapGesture { controller.setExpanded(true) }
            }
        }
    }

    private func notificationPill(_ notification: MirroredNotification) -> some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(.white.opacity(0.1))
                .frame(width: 42, height: 42)
                .overlay {
                    if let appIcon = notification.appIcon {
                        Image(nsImage: appIcon)
                            .resizable()
                            .scaledToFit()
                            .padding(7)
                    } else {
                        Image(systemName: "bell.badge.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.cyan)
                    }
                }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(notification.appName.uppercased())
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(.white.opacity(0.53))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text("SEKARANG")
                        .font(.system(size: 8, weight: .semibold))
                        .tracking(0.4)
                        .foregroundStyle(.white.opacity(0.35))
                }
                Text(notification.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(notification.message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func bezelActiveMediaPill(_ snapshot: MediaSnapshot) -> some View {
        HStack(spacing: 0) {
            Group {
                if let data = media.artwork, let image = NSImage(data: data) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 38, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.pink)
                        .frame(width: 38, height: 38)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                }
            }
            Spacer(minLength: 36)
            MusicWaveVisualizer(
                levels: audioVisualizer.levels,
                isPlaying: snapshot.isPlaying,
                isCapturing: audioVisualizer.isCapturing
            )
        }
        .padding(.horizontal, 22)
        .frame(width: controller.pillSize.width, height: 40, alignment: .center)
        .accessibilityLabel("Sedang memutar \(snapshot.title) oleh \(snapshot.artist)")
    }

    private var expandedNook: some View {
        VStack(spacing: 12) {
            HStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(colors: [.cyan.opacity(0.9), .blue.opacity(0.8), .purple.opacity(0.9)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 32, height: 32)
                    .overlay {
                        Image(systemName: "sparkle")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                VStack(alignment: .leading, spacing: 1) {
                    Text("NotchMe")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("QUICK CONTROL CENTER")
                        .font(.system(size: 8, weight: .medium))
                        .tracking(1.15)
                        .foregroundStyle(.white.opacity(0.38))
                }
                Spacer()
                Circle()
                    .fill(Color.green.opacity(0.9))
                    .frame(width: 6, height: 6)
                Text("READY")
                    .font(.system(size: 8, weight: .semibold))
                    .tracking(0.7)
                    .foregroundStyle(.white.opacity(0.45))
                Picker("Presentation style", selection: $appearanceStyle) {
                    Text("Bezel").tag("bezel")
                    Text("Island").tag("island")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 112)
                Button {
                    controller.setExpanded(false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.66))
                        .frame(width: 26, height: 26)
                        .background(.white.opacity(0.075), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Tutup NotchMe")
            }

            HStack(spacing: 5) {
                ForEach(visibleSections) { item in
                    Button {
                        section = item
                    } label: {
                        Image(systemName: item.symbol)
                            .font(.system(size: 12, weight: section == item ? .semibold : .medium))
                            .foregroundStyle(section == item ? .white : .white.opacity(0.45))
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                            .background(section == item ? Color.white.opacity(0.14) : Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.white.opacity(section == item ? 0.12 : 0.035), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help(item.rawValue)
                }
            }

            Group {
                switch section {
                case .home: homeContent
                case .media: mediaContent
                case .mirror: mirrorContent
                case .calendar: calendarContent
                case .notes: notesContent
                case .tasks: tasksContent
                case .stopwatch: stopwatchContent
                case .tray: trayContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(16)
        .frame(width: 430, height: 390)
        .background {
            if appearanceStyle == "bezel" {
                NotchMeShape(topCornerRadius: 0, bottomCornerRadius: 25)
                    .fill(.black)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 25, style: .continuous)
                        .fill(glassAppearance ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color(red: 0.025, green: 0.03, blue: 0.05)))
                    Circle()
                        .fill(Color.cyan.opacity(glassAppearance ? 0.14 : 0.075))
                        .frame(width: 190, height: 190)
                        .blur(radius: 70)
                        .offset(x: 170, y: -155)
                    Circle()
                        .fill(Color.purple.opacity(glassAppearance ? 0.13 : 0.07))
                        .frame(width: 180, height: 180)
                        .blur(radius: 70)
                        .offset(x: -175, y: 155)
                }
                .clipShape(RoundedRectangle(cornerRadius: 25, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 25, style: .continuous)
                        .stroke(.white.opacity(glassAppearance ? 0.18 : 0.1), lineWidth: 1)
                }
            }
        }
        .shadow(color: appearanceStyle == "island" ? .black.opacity(0.38) : .clear, radius: 24, y: 12)
    }

    private var bezelExpandedNook: some View {
        VStack(spacing: 9) {
            HStack(spacing: 7) {
                bezelModeButton("Nook", symbol: "sparkle", selected: section == .home) { section = .home }
                bezelModeButton("Tray", symbol: "tray", selected: section == .tray) { section = .tray }
                if section != .home && section != .tray {
                    Text(section.rawValue)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.4))
                        .padding(.leading, 5)
                }
                Spacer()
                Button { controller.isPinned.toggle() } label: {
                    Image(systemName: controller.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(controller.isPinned ? .white : .white.opacity(0.48))
                        .frame(width: 26, height: 28)
                }
                .buttonStyle(.plain)
                .help(controller.isPinned ? "Lepaskan panel" : "Sematkan panel")
                Button { controller.openSettings() } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Pengaturan NotchMe")
            }

            if section == .tray {
                bezelTrayContent
            } else if section == .home {
                VStack(spacing: 8) {
                    HStack(spacing: 0) {
                        bezelMediaWidget
                            .frame(width: 178, alignment: .leading)
                        bezelDivider
                        bezelCalendarWidget
                            .frame(maxWidth: .infinity)
                        bezelDivider
                        bezelMirrorWidget
                            .frame(width: 76)
                    }
                    .frame(height: 78)
                    bezelQuickModules
                }
            } else {
                bezelModuleDetail
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(width: 570, height: 178, alignment: .top)
        .padding(.top, controller.notchTopInset)
        .frame(width: 570, height: 178 + controller.notchTopInset, alignment: .top)
        .background {
            NotchMeShape(topCornerRadius: 0, bottomCornerRadius: 30)
                .fill(.black)
        }
    }

    private var islandExpandedNook: some View {
        VStack(spacing: 9) {
            HStack(spacing: 7) {
                bezelModeButton("Nook", symbol: "sparkle", selected: section == .home) { section = .home }
                bezelModeButton("Tray", symbol: "tray", selected: section == .tray) { section = .tray }
                if section != .home && section != .tray {
                    Text(section.rawValue)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.4))
                        .padding(.leading, 5)
                }
                Spacer()
                Button { controller.isPinned.toggle() } label: {
                    Image(systemName: controller.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(controller.isPinned ? .white : .white.opacity(0.48))
                        .frame(width: 26, height: 28)
                }
                .buttonStyle(.plain)
                .help(controller.isPinned ? "Lepaskan panel" : "Sematkan panel")
                Button { controller.openSettings() } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Pengaturan NotchMe")
            }

            if section == .tray {
                bezelTrayContent
            } else if section == .home {
                VStack(spacing: 8) {
                    HStack(spacing: 0) {
                        bezelMediaWidget
                            .frame(width: 178, alignment: .leading)
                        bezelDivider
                        bezelCalendarWidget
                            .frame(maxWidth: .infinity)
                        bezelDivider
                        bezelMirrorWidget
                            .frame(width: 76)
                    }
                    .frame(height: 78)
                    bezelQuickModules
                }
            } else {
                bezelModuleDetail
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 570, height: 178, alignment: .top)
        .background {
            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(.black.opacity(0.96))
                .overlay(RoundedRectangle(cornerRadius: 34, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))
        }
        .shadow(color: .black.opacity(0.38), radius: 24, y: 12)
    }

    private var bezelDivider: some View {
        Rectangle()
            .fill(.white.opacity(0.08))
            .frame(width: 1, height: 70)
            .padding(.horizontal, 4)
    }

    private var bezelQuickModules: some View {
        HStack(spacing: 7) {
            if notesEnabled {
                quickModuleButton(title: "Notes", symbol: "note.text", value: notes.isEmpty ? "Tambahkan catatan" : notes, action: { section = .notes })
            }
            if tasksEnabled {
                quickModuleButton(title: "To-dos", symbol: "checklist", value: tasks.first.map { "\(tasks.count) tugas · \($0)" } ?? "Belum ada tugas", action: { section = .tasks })
            }
            if stopwatchEnabled {
                Button { section = .stopwatch } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "stopwatch")
                            .foregroundStyle(.cyan.opacity(0.85))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Stopwatch")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.8))
                            TimelineView(.periodic(from: .now, by: 0.1)) { context in
                                let elapsed = stopwatchElapsed + (stopwatchStartedAt.map { context.date.timeIntervalSince($0) } ?? 0)
                                Text(stopwatchString(elapsed))
                                    .font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.58))
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 9)
                    .frame(height: 32)
                    .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Buka stopwatch")
            }
        }
    }

    private func quickModuleButton(title: String, symbol: String, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .foregroundStyle(.cyan.opacity(0.85))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                    Text(value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " "))
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var bezelModuleDetail: some View {
        Group {
            if section == .tasks {
                bezelTasksDetail
            } else if section == .stopwatch {
                bezelStopwatchDetail
            } else {
                bezelStandardModuleDetail
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .frame(height: section == .tasks || section == .stopwatch ? 118 : 78)
    }

    private var bezelStandardModuleDetail: some View {
        HStack(spacing: 14) {
            switch section {
            case .media:
                if let data = media.artwork, let image = NSImage(data: data) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 58)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.pink.opacity(0.9))
                        .frame(width: 56, height: 58)
                        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(media.snapshot?.title ?? "Now Playing")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(media.snapshot?.artist ?? "Putar audio dari aplikasi apa pun")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(2)
                    if media.snapshot?.canControl == true {
                        HStack(spacing: 7) {
                            bezelTransportButton("backward.end.fill") { Task { await media.command("previous track", player: selectedPlayer == "Auto" ? (media.snapshot?.sourceName == "Spotify" ? "Spotify" : "Music") : selectedPlayer) } }
                            bezelTransportButton(media.snapshot?.isPlaying == true ? "pause.fill" : "play.fill") { Task { await media.command("playpause", player: selectedPlayer == "Auto" ? (media.snapshot?.sourceName == "Spotify" ? "Spotify" : "Music") : selectedPlayer) } }
                            bezelTransportButton("forward.end.fill") { Task { await media.command("next track", player: selectedPlayer == "Auto" ? (media.snapshot?.sourceName == "Spotify" ? "Spotify" : "Music") : selectedPlayer) } }
                            Button { toggleLyrics() } label: {
                                Image(systemName: showLyrics ? "quote.bubble.fill" : "quote.bubble")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(showLyrics ? .cyan : .white.opacity(0.62))
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        Text(media.snapshot?.sourceName ?? "Sumber audio aktif")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if showLyrics {
                    bezelLyricsDetail
                } else if let snapshot = media.snapshot {
                    TimelineView(.periodic(from: .now, by: snapshot.isPlaying ? 0.25 : 60)) { context in
                        let livePosition = max(0, snapshot.position(at: context.date))
                        let sliderUpperBound = max(snapshot.duration, livePosition, 1)
                        VStack(spacing: 2) {
                            Slider(value: Binding(
                                get: { scrubPosition ?? min(livePosition, sliderUpperBound) },
                                set: { scrubPosition = $0 }
                            ), in: 0...sliderUpperBound, onEditingChanged: { editing in
                                guard !editing, let position = scrubPosition else { return }
                                scrubPosition = nil
                                Task { await media.seek(to: position, player: selectedPlayer) }
                            })
                            .frame(width: 150)
                            HStack {
                                Text(mediaTime(livePosition))
                                Spacer()
                                Text(snapshot.duration > 0 ? "−\(mediaTime(max(0, snapshot.duration - min(livePosition, snapshot.duration))))" : "--:--")
                            }
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.42))
                        }
                    }
                }
            case .calendar:
                Image(systemName: "calendar")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.cyan)
                    .frame(width: 48, height: 48)
                if calendar.events.isEmpty {
                    Text(calendar.status)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(2)
                } else {
                    ForEach(Array(calendar.events.prefix(3))) { event in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(event.start, format: .dateTime.weekday(.abbreviated).day())
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.cyan)
                            Text(event.title)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.82))
                                .lineLimit(2)
                            Text(event.start, format: .dateTime.hour().minute())
                                .font(.system(size: 9))
                                .foregroundStyle(.white.opacity(0.46))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            case .mirror:
                if let session = camera.session {
                    CameraPreview(session: session)
                        .frame(width: 120, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .scaleEffect(x: -1, y: 1)
                } else {
                    Image(systemName: camera.needsPermission ? "camera.badge.ellipsis" : "camera")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(.cyan)
                        .frame(width: 48, height: 48)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Quick Mirror")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(camera.status)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(2)
                    if camera.needsPermission {
                        Button("Coba lagi") { Task { await camera.start() } }
                            .font(.system(size: 10, weight: .medium))
                            .buttonStyle(.plain)
                            .foregroundStyle(.cyan)
                    }
                }
            case .notes:
                Image(systemName: "note.text")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.cyan)
                    .frame(width: 42, height: 48)
                TextEditor(text: $notes)
                    .font(.system(size: 11))
                    .scrollContentBackground(.hidden)
                    .foregroundStyle(.white)
                    .padding(6)
                    .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            default:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .frame(height: 78)
    }

    private var bezelTasksDetail: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Tambah tugas…", text: $newTask)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .tint(.cyan)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .focused($isTaskFieldFocused)
                    .onSubmit(addTask)
                Button(action: addTask) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(.cyan.opacity(0.75), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Tambah tugas")
                .accessibilityLabel("Tambah tugas")
            }

            if tasks.isEmpty {
                Label("Belum ada tugas. Tambahkan di atas.", systemImage: "checklist")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(Array(tasks.enumerated()), id: \.offset) { index, task in
                                HStack(spacing: 9) {
                                    Text("\(index + 1)")
                                        .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                                        .foregroundStyle(.cyan)
                                        .frame(width: 18)
                                    Text(task)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.92))
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Button {
                                        var updated = tasks
                                        updated.remove(at: index)
                                        savedTasks = updated.joined(separator: "\n")
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.white.opacity(0.65))
                                            .frame(width: 22, height: 22)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .help("Hapus tugas")
                                }
                                .padding(.horizontal, 8)
                                .frame(height: 26)
                                .background(.white.opacity(0.065), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .id(index)
                            }
                        }
                    }
                    .onChange(of: tasks.count) { count in
                        guard count > 0 else { return }
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(count - 1, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding(8)
        .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var bezelStopwatchDetail: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TimelineView(.periodic(from: .now, by: 0.05)) { context in
                    let elapsed = stopwatchElapsed + (stopwatchStartedAt.map { context.date.timeIntervalSince($0) } ?? 0)
                    Text(stopwatchString(elapsed))
                        .font(.system(size: 21, weight: .light, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(width: 125, alignment: .leading)
                }
                Button {
                    if stopwatchStartedAt == nil {
                        stopwatchStartedAt = .now
                    } else {
                        stopwatchElapsed = currentStopwatchElapsed
                        stopwatchStartedAt = nil
                    }
                } label: {
                    Label(stopwatchStartedAt == nil ? "Mulai" : "Jeda", systemImage: stopwatchStartedAt == nil ? "play.fill" : "pause.fill")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(.cyan.opacity(0.65), in: Capsule())
                }
                .buttonStyle(.plain)
                Button {
                    if stopwatchStartedAt != nil { stopwatchLaps.append(currentStopwatchElapsed) }
                } label: {
                    Label("Lap", systemImage: "flag.fill")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                        .padding(.horizontal, 9)
                        .frame(height: 28)
                        .background(.white.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(stopwatchStartedAt == nil)
                .help("Catat lap saat stopwatch berjalan")
                Button {
                    stopwatchStartedAt = nil
                    stopwatchElapsed = 0
                    stopwatchLaps = []
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
            }

            if stopwatchLaps.isEmpty {
                Text("Lap akan tercatat di sini saat stopwatch berjalan.")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                HStack {
                    Text("LAP").frame(maxWidth: .infinity, alignment: .leading)
                    Text("SPLIT").frame(maxWidth: .infinity, alignment: .trailing)
                    Text("TOTAL").frame(maxWidth: .infinity, alignment: .trailing)
                }
                .font(.system(size: 8, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.white.opacity(0.55))

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(stopwatchLaps.indices, id: \.self) { index in
                                let total = stopwatchLaps[index]
                                let previous = index == 0 ? 0 : stopwatchLaps[index - 1]
                                HStack {
                                    Text("Lap \(index + 1)")
                                        .foregroundStyle(.cyan)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(stopwatchString(total - previous))
                                        .foregroundStyle(.white.opacity(0.78))
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                    Text(stopwatchString(total))
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity, alignment: .trailing)
                                }
                                .font(.system(size: 9, weight: .medium, design: .rounded).monospacedDigit())
                                .padding(.horizontal, 8)
                                .frame(height: 22)
                                .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .id(index)
                            }
                        }
                    }
                    .onChange(of: stopwatchLaps.count) { count in
                        guard count > 0 else { return }
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(count - 1, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding(8)
        .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var bezelLyricsDetail: some View {
        Group {
            if media.lyrics.isEmpty {
                VStack(spacing: 5) {
                    Text(media.lyricsMessage ?? (media.isLoadingLyrics ? "Mencari lirik…" : "Lirik belum tersedia"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.58))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    if !media.isLoadingLyrics, media.snapshot != nil {
                        Button("Coba lagi") { media.retryLyrics() }
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.cyan)
                            .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 68)
            } else if let snapshot = media.snapshot {
                SyncedLyricsView(
                    lines: media.lyrics,
                    position: snapshot.position,
                    observedAt: snapshot.observedAt,
                    isPlaying: snapshot.isPlaying,
                    isSynced: media.lyricsAreSynced,
                    timeOffset: media.lyricsTimeOffset,
                    compact: true
                )
                .frame(maxWidth: .infinity, minHeight: 68, maxHeight: 68)
            }
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(.white.opacity(0.09))
                .frame(width: 1, height: 58)
        }
    }

    private var bezelMediaWidget: some View {
        HStack(spacing: 8) {
            Button { section = .media } label: {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.white.opacity(0.08))
                    .frame(width: 52, height: 58)
                    .overlay {
                        if let data = media.artwork, let image = NSImage(data: data) {
                            Image(nsImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 52, height: 58)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        } else {
                            Image(systemName: "music.note")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(.pink.opacity(0.9))
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "music.note")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 16, height: 16)
                            .background(.pink, in: RoundedRectangle(cornerRadius: 5))
                            .offset(x: 3, y: 3)
                    }
            }
            .buttonStyle(.plain)
            .help("Buka kontrol media")

            VStack(alignment: .leading, spacing: 4) {
                Button { section = .media } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(showLyrics ? "Lyrics" : "Media")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.48))
                        if showLyrics {
                            Text(media.currentLyric ?? media.snapshot?.title ?? "Lirik")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(1)
                                .multilineTextAlignment(.leading)
                            if media.currentLyric == nil {
                                Text(media.isLoadingLyrics ? "Mencari lirik…" : (media.lyricsMessage ?? media.snapshot?.artist ?? "Lirik belum tersedia"))
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.55))
                                    .lineLimit(1)
                            }
                        } else {
                            Text(media.snapshot?.title ?? "Now Playing")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(media.snapshot?.artist ?? (media.snapshot?.sourceName ?? "Putar audio dari aplikasi apa pun"))
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(1)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("Buka kontrol media")

                if media.snapshot?.canControl == true {
                    HStack(spacing: 5) {
                        bezelTransportButton("backward.end.fill") { Task { await media.command("previous track", player: selectedPlayer == "Auto" ? (media.snapshot?.sourceName == "Spotify" ? "Spotify" : "Music") : selectedPlayer) } }
                        bezelTransportButton(media.snapshot?.isPlaying == true ? "pause.fill" : "play.fill") {
                            Task { await media.command("playpause", player: selectedPlayer == "Auto" ? (media.snapshot?.sourceName == "Spotify" ? "Spotify" : "Music") : selectedPlayer) }
                        }
                        bezelTransportButton("forward.end.fill") { Task { await media.command("next track", player: selectedPlayer == "Auto" ? (media.snapshot?.sourceName == "Spotify" ? "Spotify" : "Music") : selectedPlayer) } }
                        Button { toggleLyrics() } label: {
                            Image(systemName: showLyrics ? "quote.bubble.fill" : "quote.bubble")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(showLyrics ? .cyan : .white.opacity(0.58))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help(showLyrics ? "Tampilkan info lagu" : "Tampilkan lirik")
                    }
                    .padding(.top, 1)
                } else {
                    Text(media.snapshot?.sourceName ?? "Sumber audio aktif")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                        .padding(.top, 1)
                }
            }
        }
    }

    private func bezelTransportButton(_ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.82))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var bezelCalendarWidget: some View {
        Button { section = .calendar } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(Date.now.formatted(.dateTime.month(.abbreviated)))
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    HStack(spacing: 10) {
                        ForEach(Array(bezelWeekDates.enumerated()), id: \.offset) { index, date in
                            VStack(spacing: 4) {
                                Text(date.formatted(.dateTime.weekday(.narrow)).uppercased())
                                    .font(.system(size: 7, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.38))
                                Text(date.formatted(.dateTime.day()))
                                    .font(.system(size: 10, weight: Calendar.current.isDateInToday(date) ? .bold : .medium, design: .rounded))
                                    .foregroundStyle(Calendar.current.isDateInToday(date) ? .cyan : .white.opacity(index == 1 ? 0.45 : 0.72))
                                    .frame(minWidth: 15, minHeight: 16)
                                    .background(Calendar.current.isDateInToday(date) ? .blue.opacity(0.22) : .clear, in: Capsule())
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                HStack(spacing: 6) {
                    Image(systemName: "calendar")
                        .font(.system(size: 9, weight: .medium))
                    Text(calendar.events.first?.title ?? "Nothing for today")
                        .font(.system(size: 9, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.42))
                .frame(maxWidth: .infinity)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Buka kalender")
    }

    private var bezelWeekDates: [Date] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let weekday = calendar.component(.weekday, from: today)
        let mondayOffset = (weekday + 5) % 7
        let monday = calendar.date(byAdding: .day, value: -mondayOffset, to: today) ?? today
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: monday) }
    }

    private var bezelMirrorWidget: some View {
        Button { section = .mirror } label: {
            VStack(spacing: 5) {
                Image(systemName: "web.camera.fill")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.72))
                    .frame(width: 52, height: 52)
                    .background(.white.opacity(0.13), in: Circle())
                Text("Mirror")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.white.opacity(0.48))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Buka Quick Mirror")
    }

    private func bezelModeButton(_ title: String, symbol: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(selected ? .white : .white.opacity(0.52))
                .padding(.horizontal, 10)
                .frame(height: 27)
                .background(selected ? Color.white.opacity(0.15) : .clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func bezelShortcut(_ title: String, detail: String, symbol: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(tint.opacity(0.17))
                    .frame(width: 34, height: 34)
                    .overlay {
                        Image(systemName: symbol)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(tint.opacity(0.95))
                    }
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(detail)
                        .font(.system(size: 9, weight: .regular))
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.32))
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 66, maxHeight: 66)
            .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(.white.opacity(0.055), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func bezelQuickLink(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
        }
        .buttonStyle(.plain)
    }

    private var bezelTrayContent: some View {
        VStack(spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: isDropTargeted ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
                    .foregroundStyle(isDropTargeted ? .cyan : .white.opacity(0.55))
                Text(isDropTargeted ? "Lepaskan file untuk menyimpannya" : "Drop file ke shelf, lalu AirDrop langsung dari notch")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.54))
                Spacer()
                if tray.items.contains(where: \.isFile) {
                    Button {
                        tray.airDropAllFiles()
                    } label: {
                        HStack(spacing: 4) {
                            AirDropMark()
                                .frame(width: 12, height: 12)
                            Text("AirDrop")
                        }
                        .font(.system(size: 9, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.cyan)
                    .help("AirDrop semua file di tray")
                }
                if !tray.items.isEmpty {
                    Button("Clear") { tray.clear() }
                        .font(.system(size: 9, weight: .semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.44))
                }
            }
            if tray.items.isEmpty {
                Text("File shelf kosong")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.42))
                    .frame(maxWidth: .infinity, minHeight: 70)
                    .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(tray.items) { item in
                            HStack(spacing: 7) {
                                Image(systemName: item.symbol)
                                    .foregroundStyle(.cyan.opacity(0.75))
                                Text(item.name)
                                    .font(.system(size: 9, weight: .medium))
                                    .lineLimit(1)
                                    .frame(maxWidth: 110)
                                if item.isFile {
                                    Button { tray.preview(URL(fileURLWithPath: item.path)) } label: { Image(systemName: "eye") }
                                        .buttonStyle(.plain)
                                        .help("Quick Look")
                                    Button { tray.airDrop(item) } label: {
                                        AirDropMark()
                                            .frame(width: 14, height: 14)
                                    }
                                        .buttonStyle(.plain)
                                        .help("AirDrop")
                                } else {
                                    Button { tray.activate(item) } label: {
                                        Image(systemName: item.kind == "link" ? "arrow.up.right" : "doc.on.doc")
                                    }
                                    .buttonStyle(.plain)
                                    .help(item.kind == "link" ? "Buka tautan" : "Salin teks")
                                }
                                Button { tray.remove(item) } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.plain)
                            }
                            .foregroundStyle(.white.opacity(0.72))
                            .padding(.horizontal, 9)
                            .frame(height: 42)
                            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
                        }
                    }
                }
            }
        }
    }

    private var homeContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(Date.now.formatted(date: .complete, time: .omitted))
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white)
            Text("Ruang cepat untuk hal yang kamu pakai setiap hari.")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.52))
            HStack(spacing: 10) {
                infoCard(title: "To-dos", value: "\(tasks.count) tugas", symbol: "checklist")
                infoCard(title: "Stopwatch", value: stopwatchStartedAt == nil ? stopwatchString(stopwatchElapsed) : "Berjalan · \(stopwatchString(currentStopwatchElapsed))", symbol: "stopwatch")
            }
            infoCard(title: "Notes", value: notes.isEmpty ? "Belum ada catatan" : String(notes.prefix(54)), symbol: "note.text")
        }
    }

    private var mediaContent: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                sectionHeading("Now Playing", subtitle: "Kontrol musik langsung dari notch")
                Spacer()
                Button { toggleLyrics() } label: {
                    Label("Lirik", systemImage: showLyrics ? "quote.bubble.fill" : "quote.bubble")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(showLyrics ? .cyan : .white.opacity(0.7))
                }
                .buttonStyle(.plain)
                .help(showLyrics ? "Tutup lirik" : "Tampilkan lirik lagu")
                Picker("Pemutar", selection: $selectedPlayer) {
                    Text("Otomatis (Semua sumber)").tag("Auto")
                    Text("Apple Music").tag("Music")
                    Text("Spotify").tag("Spotify")
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 112)
            }

            if showLyrics {
                lyricsPanel
            } else if let snapshot = media.snapshot {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.white.opacity(0.09))
                        .frame(width: 62, height: 62)
                        .overlay {
                            if let data = media.artwork, let image = NSImage(data: data) {
                                Image(nsImage: image)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 62, height: 62)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            } else {
                                Image(systemName: "music.note")
                                    .font(.system(size: 23, weight: .light))
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                        }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(snapshot.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                        Text(snapshot.artist).font(.system(size: 12)).foregroundStyle(.white.opacity(0.58)).lineLimit(1)
                        Text(snapshot.album).font(.system(size: 10)).foregroundStyle(.white.opacity(0.38)).lineLimit(1)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(moduleSurface())

                TimelineView(.periodic(from: .now, by: snapshot.isPlaying ? 0.25 : 60)) { context in
                    let livePosition = max(0, snapshot.position(at: context.date))
                    let sliderUpperBound = max(snapshot.duration, livePosition, 1)
                    VStack(spacing: 3) {
                        Slider(value: Binding(
                            get: { scrubPosition ?? min(livePosition, sliderUpperBound) },
                            set: { scrubPosition = $0 }
                        ), in: 0...sliderUpperBound, onEditingChanged: { isEditing in
                            guard !isEditing, let position = scrubPosition else { return }
                            scrubPosition = nil
                            Task { await media.seek(to: position, player: selectedPlayer) }
                        })
                        HStack {
                            Text(mediaTime(livePosition))
                            Spacer()
                            Text(snapshot.duration > 0 ? "−\(mediaTime(max(0, snapshot.duration - min(livePosition, snapshot.duration))))" : "--:--")
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.42))
                    }
                }

                if snapshot.canControl {
                    HStack(spacing: 26) {
                        mediaControl("backward.end.fill") { Task { await media.command("previous track", player: selectedPlayer == "Auto" ? (snapshot.sourceName == "Spotify" ? "Spotify" : "Music") : selectedPlayer) } }
                        mediaControl(snapshot.isPlaying ? "pause.fill" : "play.fill", prominent: true) {
                            Task { await media.command("playpause", player: selectedPlayer == "Auto" ? (snapshot.sourceName == "Spotify" ? "Spotify" : "Music") : selectedPlayer) }
                        }
                        mediaControl("forward.end.fill") { Task { await media.command("next track", player: selectedPlayer == "Auto" ? (snapshot.sourceName == "Spotify" ? "Spotify" : "Music") : selectedPlayer) } }
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Text("Kontrol play/pause/seek hanya tersedia untuk Apple Music & Spotify. Sumber ini terdeteksi dari audio aktif.")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.45))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: media.needsAutomationPermission ? "lock.shield" : "music.note")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.white.opacity(0.65))
                    Text(media.message ?? "Putar audio dari aplikasi apa pun (browser, WhatsApp, VC/call, dll) atau pilih Apple Music/Spotify.")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.58))
                        .multilineTextAlignment(.center)
                    if media.needsAutomationPermission {
                        Text("Izinkan NotchMe mengontrol pemutar musik di System Settings → Privacy & Security → Automation.")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.38))
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var mirrorContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("Quick Mirror", subtitle: "Preview kamera hanya aktif saat tab ini dibuka")
            Group {
                if let session = camera.session {
                    CameraPreview(session: session)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .scaleEffect(x: -1, y: 1)
                } else {
                    VStack(spacing: 9) {
                        Image(systemName: camera.needsPermission ? "camera.badge.ellipsis" : "camera")
                            .font(.system(size: 26, weight: .light))
                        Text(camera.status)
                            .font(.system(size: 12))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(.white.opacity(0.62))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(16)
                    .background(moduleSurface())
                }
            }
            .frame(height: 230)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(.white.opacity(0.065), lineWidth: 1)
            }
            Text("Video diproses lokal. Kamera berhenti saat kamu berpindah tab atau menutup Nook.")
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.42))
        }
    }

    private var calendarContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("Upcoming", subtitle: "Acara dari kalender macOS selama 7 hari ke depan")
            if calendar.events.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: calendar.needsPermission ? "calendar.badge.exclamationmark" : "calendar")
                        .font(.system(size: 24, weight: .light))
                    Text(calendar.status)
                        .font(.system(size: 12))
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.white.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(16)
                .background(moduleSurface())
            } else {
                ScrollView {
                    VStack(spacing: 7) {
                        ForEach(calendar.events) { event in
                            HStack(spacing: 10) {
                                VStack(spacing: 2) {
                                    Text(event.start, format: .dateTime.weekday(.abbreviated))
                                        .font(.system(size: 9, weight: .medium))
                                    Text(event.start, format: .dateTime.day())
                                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                                }
                                .foregroundStyle(.white.opacity(0.64))
                                .frame(width: 35)
                                Rectangle()
                                    .fill(.white.opacity(0.15))
                                    .frame(width: 1, height: 34)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(event.title)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(event.start, format: .dateTime.hour().minute())
                                        .font(.system(size: 10))
                                        .foregroundStyle(.white.opacity(0.48))
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(10)
                            .background(moduleSurface(cornerRadius: 13))
                        }
                    }
                }
            }
            if calendar.needsPermission {
                Text("Izinkan NotchMe membaca kalender di System Settings → Privacy & Security → Calendars.")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.4))
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func mediaControl(_ symbol: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: prominent ? 17 : 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: prominent ? 42 : 30, height: prominent ? 42 : 30)
                .background(.white.opacity(prominent ? 0.17 : 0.08), in: Circle())
        }
        .buttonStyle(.plain)
    }

    private func mediaTime(_ seconds: Double) -> String {
        let value = max(0, Int(seconds))
        return String(format: "%d:%02d", value / 60, value % 60)
    }

    private var lyricsPanel: some View {
        Group {
            if media.lyrics.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: media.isLoadingLyrics ? "hourglass" : "quote.bubble")
                        .font(.system(size: 21, weight: .light))
                        .foregroundStyle(.white.opacity(0.62))
                    Text(media.lyricsMessage ?? "Putar lagu untuk mencari lirik.")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.56))
                        .multilineTextAlignment(.center)
                    if !media.isLoadingLyrics, media.snapshot != nil {
                        Button("Coba lagi") { media.retryLyrics() }
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.cyan)
                            .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 132)
            } else {
                VStack(spacing: 6) {
                    HStack(spacing: 12) {
                        Text(media.lyricsAreSynced ? "Lirik tersinkron" : "Lirik tanpa sinkronisasi")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.white.opacity(0.45))
                        Spacer()
                        Button { media.adjustLyricsOffset(by: -0.5) } label: {
                            Image(systemName: "minus.circle")
                        }
                        .help("Mundurkan lirik 0,5 detik")
                        Text(String(format: "%+.1fs", media.lyricsTimeOffset))
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.62))
                            .frame(minWidth: 38)
                        Button { media.adjustLyricsOffset(by: 0.5) } label: {
                            Image(systemName: "plus.circle")
                        }
                        .help("Majukan lirik 0,5 detik")
                    }
                    .buttonStyle(.plain)
                    if let snapshot = media.snapshot {
                        SyncedLyricsView(
                            lines: media.lyrics,
                            position: snapshot.position,
                            observedAt: snapshot.observedAt,
                            isPlaying: snapshot.isPlaying,
                            isSynced: media.lyricsAreSynced,
                            timeOffset: media.lyricsTimeOffset
                        )
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 132, maxHeight: 132)
            }
        }
        .padding(12)
        .background(moduleSurface())
    }

    private func infoCard(title: String, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.58))
            Text(value.isEmpty ? "—" : value)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 67, alignment: .leading)
        .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
    }

    private var notesContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("Quick Notes", subtitle: "Tersimpan lokal di Mac ini")
            TextEditor(text: $notes)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .foregroundStyle(.white)
                .padding(10)
                .background(moduleSurface())
        }
    }

    private var tasksContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("To-dos", subtitle: "Daftar tugas tersimpan di perangkat")
            HStack(spacing: 8) {
                TextField("Tambah tugas…", text: $newTask)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .tint(.cyan)
                    .padding(10)
                    .background(moduleSurface(cornerRadius: 12))
                    .focused($isTaskFieldFocused)
                    .onSubmit(addTask)
                Button(action: addTask) {
                    Image(systemName: "plus")
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(
                            LinearGradient(colors: [.cyan.opacity(0.75), .blue.opacity(0.8), .purple.opacity(0.8)], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help("Tambah tugas")
                .accessibilityLabel("Tambah tugas")
            }
            ScrollView {
                if tasks.isEmpty {
                    HStack(spacing: 9) {
                        Image(systemName: "checklist")
                            .foregroundStyle(.cyan)
                        Text("Tugas baru akan muncul di sini.")
                            .foregroundStyle(.white.opacity(0.78))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .background(moduleSurface(cornerRadius: 12))
                } else {
                    VStack(spacing: 6) {
                        ForEach(Array(tasks.enumerated()), id: \.offset) { index, task in
                            HStack(spacing: 9) {
                                Text("\(index + 1)")
                                    .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.cyan)
                                    .frame(width: 20)
                                Text(task)
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Button {
                                    var updated = tasks
                                    updated.remove(at: index)
                                    savedTasks = updated.joined(separator: "\n")
                                } label: {
                                    Image(systemName: "xmark")
                                        .foregroundStyle(.white.opacity(0.62))
                                        .frame(width: 24, height: 24)
                                }
                                .buttonStyle(.plain)
                                .help("Hapus tugas")
                            }
                            .font(.system(size: 13, weight: .medium))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 40)
                            .background(moduleSurface(cornerRadius: 12))
                        }
                    }
                }
            }
        }
    }

    private var currentStopwatchElapsed: TimeInterval {
        stopwatchElapsed + (stopwatchStartedAt.map { Date.now.timeIntervalSince($0) } ?? 0)
    }

    private var stopwatchContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionHeading("Stopwatch", subtitle: "Catat waktu tanpa batas")
                Spacer()
                Circle()
                    .fill(stopwatchStartedAt == nil ? .white.opacity(0.2) : Color.green)
                    .frame(width: 7, height: 7)
                Text(stopwatchStartedAt == nil ? "SIAP" : "BERJALAN")
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.48))
            }

            TimelineView(.periodic(from: .now, by: 0.05)) { context in
                let elapsed = stopwatchElapsed + (stopwatchStartedAt.map { context.date.timeIntervalSince($0) } ?? 0)
                let progress = (elapsed.truncatingRemainder(dividingBy: 60)) / 60
                ZStack {
                    Circle()
                        .stroke(.white.opacity(0.07), lineWidth: 6)
                    Circle()
                        .trim(from: 0, to: progress)
                        .stroke(
                            AngularGradient(colors: [.cyan, .blue, .purple], center: .center, startAngle: .degrees(0), endAngle: .degrees(290)),
                            style: StrokeStyle(lineWidth: 6, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 3) {
                        Text(stopwatchString(elapsed))
                            .font(.system(size: 34, weight: .light, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                            .contentTransition(.numericText())
                        Text("ELAPSED TIME")
                            .font(.system(size: 8, weight: .medium))
                            .tracking(1.7)
                            .foregroundStyle(.white.opacity(0.35))
                    }
                }
                .frame(width: 154, height: 154)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(moduleSurface())
            }

            HStack(spacing: 8) {
                Button {
                    if stopwatchStartedAt == nil {
                        stopwatchStartedAt = .now
                    } else {
                        stopwatchElapsed = currentStopwatchElapsed
                        stopwatchStartedAt = nil
                    }
                } label: {
                    Label(stopwatchStartedAt == nil ? "Mulai" : "Jeda", systemImage: stopwatchStartedAt == nil ? "play.fill" : "pause.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(StopwatchButtonStyle(primary: true))
                Button {
                    if stopwatchStartedAt != nil { stopwatchLaps.append(currentStopwatchElapsed) }
                } label: {
                    Label("Lap", systemImage: "flag.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(StopwatchButtonStyle())
                .disabled(stopwatchStartedAt == nil)
                Button {
                    stopwatchStartedAt = nil
                    stopwatchElapsed = 0
                    stopwatchLaps = []
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .frame(width: 38)
                }
                .buttonStyle(StopwatchButtonStyle())
                .help("Reset stopwatch")
            }

            if !stopwatchLaps.isEmpty {
                VStack(spacing: 4) {
                    HStack {
                        Text("LAP").frame(maxWidth: .infinity, alignment: .leading)
                        Text("SPLIT").frame(maxWidth: .infinity, alignment: .trailing)
                        Text("TOTAL").frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .font(.system(size: 8, weight: .semibold))
                    .tracking(1)
                    .foregroundStyle(.white.opacity(0.55))

                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 4) {
                                ForEach(stopwatchLaps.indices, id: \.self) { index in
                                    let total = stopwatchLaps[index]
                                    let previous = index == 0 ? 0 : stopwatchLaps[index - 1]
                                    HStack {
                                        Text("Lap \(index + 1)")
                                            .foregroundStyle(.cyan)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Text(stopwatchString(total - previous))
                                            .foregroundStyle(.white.opacity(0.78))
                                            .frame(maxWidth: .infinity, alignment: .trailing)
                                        Text(stopwatchString(total))
                                            .foregroundStyle(.white)
                                            .frame(maxWidth: .infinity, alignment: .trailing)
                                    }
                                    .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                                    .padding(.horizontal, 8)
                                    .frame(height: 26)
                                    .background(moduleSurface(cornerRadius: 8))
                                    .id(index)
                                }
                            }
                        }
                        .frame(maxHeight: 120)
                        .onAppear {
                            proxy.scrollTo(stopwatchLaps.count - 1, anchor: .bottom)
                        }
                        .onChange(of: stopwatchLaps.count) { count in
                            guard count > 0 else { return }
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(count - 1, anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func stopwatchString(_ interval: TimeInterval) -> String {
        let totalCentiseconds = max(0, Int(interval * 100))
        let centiseconds = totalCentiseconds % 100
        let totalSeconds = totalCentiseconds / 100
        let seconds = totalSeconds % 60
        let minutes = (totalSeconds / 60) % 60
        let hours = totalSeconds / 3600
        if hours > 0 {
            return String(format: "%02d:%02d:%02d.%02d", hours, minutes, seconds, centiseconds)
        }
        return String(format: "%02d:%02d.%02d", minutes, seconds, centiseconds)
    }

    private var trayContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("File Tray", subtitle: "Tarik file ke NotchMe untuk menyimpannya sementara")
            HStack(spacing: 8) {
                Image(systemName: isDropTargeted ? "tray.and.arrow.down.fill" : "tray.and.arrow.down")
                    .foregroundStyle(isDropTargeted ? .white : .white.opacity(0.55))
                Text(isDropTargeted ? "Lepaskan untuk menyimpan" : "Drop file ke panel notch")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.58))
                Spacer()
                if !tray.items.isEmpty {
                    Button("Bersihkan") { tray.clear() }
                        .font(.system(size: 10, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.48))
                }
            }
            .padding(11)
            .background(moduleSurface(cornerRadius: 13, highlighted: isDropTargeted))

            if tray.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 25, weight: .light))
                    Text("Tray kosong")
                        .font(.system(size: 13, weight: .medium))
                    Text("Seret satu atau beberapa file ke panel NotchMe.")
                        .font(.system(size: 11))
                }
                .foregroundStyle(.white.opacity(0.62))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(16)
                .background(moduleSurface())
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(tray.items) { item in
                            HStack(spacing: 9) {
                                Image(systemName: item.symbol)
                                    .foregroundStyle(.white.opacity(0.55))
                                Text(item.name)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if item.isFile {
                                    let url = URL(fileURLWithPath: item.path)
                                    Button { tray.preview(url) } label: {
                                        Image(systemName: "eye")
                                    }
                                    .help("Quick Look")
                                    .buttonStyle(.plain)
                                    Button { tray.airDrop(item) } label: {
                                        AirDropMark()
                                            .frame(width: 15, height: 15)
                                    }
                                    .help("AirDrop")
                                    .buttonStyle(.plain)
                                    ShareLink(item: url) {
                                        Image(systemName: "square.and.arrow.up")
                                    }
                                    .help("Bagikan / AirDrop")
                                } else {
                                    Button { tray.activate(item) } label: {
                                        Image(systemName: item.kind == "link" ? "arrow.up.right" : "doc.on.doc")
                                    }
                                    .help(item.kind == "link" ? "Buka tautan" : "Salin teks")
                                    .buttonStyle(.plain)
                                }
                                Button { tray.remove(item) } label: {
                                    Image(systemName: "xmark")
                                }
                                .help("Hapus dari tray")
                                .buttonStyle(.plain)
                            }
                            .font(.system(size: 11))
                            .padding(9)
                            .background(moduleSurface(cornerRadius: 12))
                            .contextMenu {
                                if item.isFile {
                                    let url = URL(fileURLWithPath: item.path)
                                    Button("Quick Look") { tray.preview(url) }
                                    Button("AirDrop") { tray.airDrop(item) }
                                    ShareLink(item: url) { Label("Bagikan / AirDrop", systemImage: "square.and.arrow.up") }
                                } else {
                                    Button(item.kind == "link" ? "Buka tautan" : "Salin teks") { tray.activate(item) }
                                }
                                Button("Hapus dari tray", role: .destructive) { tray.remove(item) }
                            }
                        }
                    }
                }
            }

            Divider().overlay(.white.opacity(0.1))
            VStack(alignment: .leading, spacing: 8) {
                Text("Clipboard teks")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.58))
                Button("Ambil teks dari clipboard") {
                    clipboardText = NSPasteboard.general.string(forType: .string) ?? "Clipboard tidak berisi teks."
                }
                .buttonStyle(PillButtonStyle(secondary: true))
                Text(clipboardText.isEmpty ? "Clipboard hanya dibaca setelah tombol ditekan." : clipboardText)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.83))
                    .lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .background(moduleSurface())
        }
    }

    private func sectionHeading(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
            Text(subtitle).font(.system(size: 11)).foregroundStyle(.white.opacity(0.5))
        }
    }

    private func moduleSurface(cornerRadius: CGFloat = 16, highlighted: Bool = false) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(highlighted ? Color.cyan.opacity(0.11) : Color.white.opacity(0.055))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(highlighted ? Color.cyan.opacity(0.28) : Color.white.opacity(0.065), lineWidth: 1)
            }
    }

    private func addTask() {
        let trimmed = newTask.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            isTaskFieldFocused = true
            return
        }
        withAnimation(.easeOut(duration: 0.2)) {
            savedTasks = (tasks + [trimmed]).joined(separator: "\n")
        }
        newTask = ""
        isTaskFieldFocused = false
    }

    private func toggleLyrics() {
        showLyrics.toggle()
        if showLyrics { media.requestLyrics() }
    }
}

private struct MiniVisualizer: View {
    let isPlaying: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.18, paused: !isPlaying)) { context in
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<5, id: \.self) { index in
                    let phase = context.date.timeIntervalSinceReferenceDate * 7 + Double(index) * 1.15
                    let height = isPlaying ? 3 + (sin(phase) + 1) * 5 : 3
                    Capsule()
                        .fill(.white.opacity(0.8))
                        .frame(width: 2, height: CGFloat(height))
                }
            }
            .frame(width: 18, height: 14)
        }
        .accessibilityLabel(isPlaying ? "Musik sedang diputar" : "Musik dijeda")
    }
}

private struct MusicWaveVisualizer: View {
    let levels: [Double]
    let isPlaying: Bool
    let isCapturing: Bool
    private let barCount = 9

    var body: some View {
        HStack(alignment: .center, spacing: 1.5) {
            ForEach(0..<barCount, id: \.self) { index in
                let levelIndex = levels.isEmpty
                    ? 0
                    : Int((Double(index) / Double(barCount - 1) * Double(levels.count - 1)).rounded())
                let level = isCapturing && isPlaying && levels.indices.contains(levelIndex) ? levels[levelIndex] : 0
                let barHeight = 2 + level * 10
                Capsule()
                    .fill(LinearGradient(
                        colors: [.white.opacity(0.72), .cyan.opacity(0.95)],
                        startPoint: .top,
                        endPoint: .bottom
                    ))
                    .frame(width: 1.8, height: CGFloat(barHeight))
                    .animation(.easeOut(duration: 0.06), value: barHeight)
            }
        }
        .frame(width: 29, height: 14)
        .help(isCapturing
            ? "Visualizer mengikuti level audio pemutar"
            : "Izinkan perekaman audio NotchMe di Pengaturan Sistem agar gelombang mengikuti lagu")
        .accessibilityLabel(isCapturing ? "Visualizer audio aktif" : "Visualizer audio tidak tersedia")
    }
}

private struct MarqueeText: View {
    let text: String
    let font: Font
    let color: Color
    @State private var contentWidth: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let overflow = max(0, contentWidth - geometry.size.width)
            Text(text)
                .font(font)
                .foregroundStyle(color)
                .fixedSize(horizontal: true, vertical: false)
                .background {
                    GeometryReader { measured in
                        Color.clear.preference(key: MarqueeWidthKey.self, value: measured.size.width)
                    }
                }
                .offset(x: overflow > 1 ? -overflow : 0)
                .animation(
                    overflow > 1
                        ? .linear(duration: max(3, Double(overflow / 24)))
                            .delay(0.65)
                            .repeatForever(autoreverses: true)
                        : .default,
                    value: overflow > 1
                )
        }
        .clipped()
        .onPreferenceChange(MarqueeWidthKey.self) { contentWidth = $0 }
        .frame(height: 13)
        .accessibilityLabel(text)
    }
}

private struct MarqueeWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

@MainActor
private final class MediaManager: ObservableObject {
    @Published private(set) var snapshot: MediaSnapshot?
    @Published private(set) var artwork: Data?
    @Published private(set) var message: String?
    @Published private(set) var needsAutomationPermission = false
    @Published private(set) var lyrics: [LyricLine] = []
    @Published private(set) var lyricsAreSynced = false
    @Published private(set) var isLoadingLyrics = false
    @Published private(set) var lyricsMessage: String?
    @Published private(set) var lyricTrackID = ""
    @Published private(set) var lyricsTimeOffset = UserDefaults.standard.double(forKey: "notchme.lyrics.timeOffset")
    private let observer = MediaObserver()
    private let lyricsService = LyricsService()
    private var artworkTrackKey = ""
    private var lyricTrackKey = ""
    private var lyricsLookupKey = ""
    private var lyricsTask: Task<Void, Never>?

    var currentLyricIndex: Int? {
        guard !lyrics.isEmpty else { return nil }
        guard lyricsAreSynced, let snapshot else { return 0 }
        return LyricsSyncEngine.activeIndex(
            lines: lyrics,
            elapsed: snapshot.position(at: .now),
            timeOffset: lyricsTimeOffset
        )
    }

    var currentLyric: String? {
        guard let index = currentLyricIndex, lyrics.indices.contains(index) else { return nil }
        return lyrics[index].text
    }

    func refresh(player: String) async {
        let observation = await observer.read(player: player)
        guard let currentSnapshot = observation.snapshot else {
            snapshot = nil
            artwork = nil
            artworkTrackKey = ""
            clearLyrics()
            message = observation.message
            needsAutomationPermission = observation.needsAutomationPermission
            return
        }

        let trackKey = "\(player)|\(currentSnapshot.bundleID ?? "")|\(currentSnapshot.title)|\(currentSnapshot.artist)|\(currentSnapshot.album)"
        let playbackJustStarted = currentSnapshot.isPlaying && snapshot?.isPlaying != true
        let lyricIdentity = currentSnapshot.isTrackMetadata
            ? "\(currentSnapshot.title)|\(currentSnapshot.artist)|\(currentSnapshot.album)"
            : ""
        let lyricTrackChanged = lyricIdentity != lyricTrackKey
        snapshot = currentSnapshot
        let lyricKey = lyricIdentity
        if lyricTrackChanged {
            lyricTrackKey = lyricKey
            lyricTrackID = lyricKey
            lyricsTask?.cancel()
            lyricsTask = nil
            lyrics = []
            lyricsAreSynced = false
            lyricsLookupKey = ""
            isLoadingLyrics = false
            lyricsMessage = nil
        }
        // Lyrics only for real track metadata (Apple Music/Spotify track info).
        if currentSnapshot.isTrackMetadata {
            if lyricTrackChanged || (currentSnapshot.isPlaying && playbackJustStarted) || (currentSnapshot.isPlaying && lyrics.isEmpty && !isLoadingLyrics && lyricsLookupKey != lyricKey) {
                requestLyrics()
            }
        } else {
            lyricsMessage = "Lirik tersedia untuk lagu (metadata track)."
        }
        if trackKey != artworkTrackKey {
            artworkTrackKey = trackKey
            artwork = nil
            artwork = await observer.artwork(for: player, bundleID: currentSnapshot.bundleID)
        }
        message = nil
        needsAutomationPermission = false
    }

    private func clearLyrics() {
        lyricsTask?.cancel()
        lyricsTask = nil
        lyricTrackKey = ""
        lyricTrackID = ""
        lyricsLookupKey = ""
        lyrics = []
        lyricsAreSynced = false
        isLoadingLyrics = false
        lyricsMessage = nil
    }

    func requestLyrics() {
        guard let snapshot else {
            lyricsMessage = "Putar lagu untuk mencari lirik."
            return
        }
        guard snapshot.isTrackMetadata else {
            lyricsMessage = "Lirik tersedia untuk lagu (metadata track)."
            return
        }
        let key = "\(snapshot.title)|\(snapshot.artist)|\(snapshot.album)"
        guard lyricsLookupKey != key || (!isLoadingLyrics && lyrics.isEmpty) else { return }
        lyricsLookupKey = key
        lyricsTask?.cancel()
        isLoadingLyrics = true
        lyricsMessage = "Mencari lirik…"
        lyricsTask = Task { await fetchLyrics(for: snapshot, key: key) }
    }

    private func fetchLyrics(for track: MediaSnapshot, key: String) async {
        defer {
            if lyricTrackKey == key { isLoadingLyrics = false }
        }
        do {
            let document = try await lyricsService.lyrics(for: LyricsTrack(snapshot: track))
            guard lyricTrackKey == key else { return }
            lyrics = document.lines
            lyricsAreSynced = document.isSynced
            lyricsMessage = nil
        } catch is CancellationError {
            return
        } catch {
            guard lyricTrackKey == key else { return }
            lyrics = []
            lyricsAreSynced = false
            // Keep lookup key to avoid auto-spamming LRCLIB on every refresh; manual retry clears it.
            lyricsLookupKey = key
            lyricsMessage = error.localizedDescription
        }
    }

    func retryLyrics() {
        lyricsLookupKey = ""
        requestLyrics()
    }

    func command(_ command: String, player: String) async {
        await observer.send(command, to: player)
        await refresh(player: player)
    }

    func seek(to seconds: Double, player: String) async {
        await observer.seek(to: seconds, in: player)
        await refresh(player: player)
    }

    func adjustLyricsOffset(by amount: TimeInterval) {
        lyricsTimeOffset = min(5, max(-5, lyricsTimeOffset + amount))
        UserDefaults.standard.set(lyricsTimeOffset, forKey: "notchme.lyrics.timeOffset")
    }
}

struct TrayDropPayload: Sendable {
    var fileURLs: [URL] = []
    var links: [URL] = []
    var texts: [String] = []

    var hasItems: Bool {
        !fileURLs.isEmpty || !links.isEmpty || !texts.isEmpty
    }
}

private struct TrayItemRecord: Codable, Identifiable {
    let id: UUID
    let name: String
    let path: String
    var kind: String?
    var payload: String?

    var isFile: Bool { kind == nil || kind == "file" }
    var symbol: String {
        switch kind {
        case "link": "link"
        case "text": "text.alignleft"
        default: "doc.fill"
        }
    }
}

@MainActor
private final class TrayManager: NSObject, ObservableObject, @preconcurrency QLPreviewPanelDataSource {
    @Published private(set) var items: [TrayItemRecord]
    private let storageKey = "notchme.tray.items"
    private var previewItems: [NSURL] = []

    override init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([TrayItemRecord].self, from: data) {
            items = decoded.filter { !$0.isFile || FileManager.default.fileExists(atPath: $0.path) }
        } else {
            items = []
        }
        super.init()
        persist()
    }

    func preview(_ url: URL) {
        guard let panel = QLPreviewPanel.shared() else { return }
        previewItems = [url as NSURL]
        panel.dataSource = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewItems.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        previewItems[index]
    }

    func receive(_ payload: TrayDropPayload) {
        for url in payload.fileURLs { store(url) }
        for link in payload.links { store(link: link) }
        for text in payload.texts { store(text: text) }
    }

    func receive(_ providers: [NSItemProvider]) {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                // Prefer in-place file representation; it's the most reliable way to get
                // a file URL from Finder drags.
                _ = provider.loadInPlaceFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { [weak self] url, _, _ in
                    guard let url = url?.standardizedFileURL else { return }
                    Task { @MainActor [weak self] in self?.store(url) }
                }
            } else if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { [weak self] object, _ in
                    guard let url = object else { return }
                    Task { @MainActor [weak self] in
                        if url.isFileURL {
                            self?.store(url.standardizedFileURL)
                        } else if Self.isSafeWebURL(url) {
                            self?.store(link: url)
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { [weak self] item, _ in
                    let url = Self.extractURL(from: item)
                    guard let url else { return }
                    Task { @MainActor [weak self] in
                        if url.isFileURL {
                            self?.store(url.standardizedFileURL)
                        } else if Self.isSafeWebURL(url) {
                            self?.store(link: url)
                        }
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.utf8PlainText.identifier, options: nil) { [weak self] item, _ in
                    let text = (item as? String) ?? (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
                    guard let text else { return }
                    Task { @MainActor [weak self] in self?.store(text: text) }
                }
            }
        }
    }

    private nonisolated static func extractURL(from item: NSSecureCoding?) -> URL? {
        if let value = item as? URL { return value }
        if let value = item as? NSURL { return value as URL }
        if let data = item as? Data {
            return URL(dataRepresentation: data, relativeTo: nil)
                ?? String(data: data, encoding: .utf8).flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        if let string = item as? String { return URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    func remove(_ item: TrayItemRecord) {
        if item.isFile { removeStoredFile(at: item.path) }
        items.removeAll { $0.id == item.id }
        persist()
    }

    func clear() {
        for item in items where item.isFile { removeStoredFile(at: item.path) }
        items = []
        persist()
    }

    private func store(_ source: URL) {
        let manager = FileManager.default
        let folder = shelfStorageDirectory
        let standardized = source.standardizedFileURL
        let didAccess = standardized.startAccessingSecurityScopedResource()
        defer { if didAccess { standardized.stopAccessingSecurityScopedResource() } }
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = folder.appendingPathComponent("\(UUID().uuidString)-\(standardized.lastPathComponent)")
            try manager.copyItem(at: standardized, to: destination)
            // Update UI/state on main actor.
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.items.insert(TrayItemRecord(id: UUID(), name: standardized.lastPathComponent, path: destination.path, kind: "file", payload: nil), at: 0)
                self.persist()
            }
        } catch {
            // A failed copy leaves the shelf unchanged; the original file stays untouched.
        }
    }

    func store(link: URL) {
        guard Self.isSafeWebURL(link) else { return }
        insert(name: link.host ?? link.absoluteString, kind: "link", payload: link.absoluteString)
    }

    func store(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = String(trimmed.prefix(16_384))
        guard !value.isEmpty else { return }
        if !value.contains(where: \.isNewline), !value.contains(" "),
           let url = URL(string: value), Self.isSafeWebURL(url) {
            store(link: url)
        } else {
            let firstLine = value.split(whereSeparator: \.isNewline).first.map(String.init) ?? value
            let title = firstLine.count > 40 ? String(firstLine.prefix(40)) + "…" : firstLine
            insert(name: title, kind: "text", payload: value)
        }
    }

    func activate(_ item: TrayItemRecord) {
        switch item.kind {
        case "link":
            guard let payload = item.payload, let url = URL(string: payload), Self.isSafeWebURL(url) else { return }
            NSWorkspace.shared.open(url)
        case "text":
            guard let payload = item.payload else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(payload, forType: .string)
        default:
            break
        }
    }

    func airDrop(_ urls: [URL]) {
        let files = urls.filter { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { return }
        if let service = NSSharingService(named: .sendViaAirDrop) {
            service.perform(withItems: files)
            return
        }
        // Fallback: open sharing picker if AirDrop service is unavailable.
        let picker = NSSharingServicePicker(items: files)
        if let view = NSApp.keyWindow?.contentView ?? NSApp.windows.first?.contentView {
            let rect = NSRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            picker.show(relativeTo: rect, of: view, preferredEdge: .minY)
        }
    }

    func airDrop(_ item: TrayItemRecord) {
        guard item.isFile else { return }
        airDrop([URL(fileURLWithPath: item.path)])
    }

    func airDropAllFiles() {
        airDrop(items.filter(\.isFile).map { URL(fileURLWithPath: $0.path) })
    }

    private func insert(name: String, kind: String, payload: String) {
        let alreadyPresent = items.contains { $0.kind == kind && $0.payload == payload }
        guard !alreadyPresent else { return }
        items.insert(TrayItemRecord(id: UUID(), name: name, path: "", kind: kind, payload: payload), at: 0)
        persist()
    }

    private var shelfStorageDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("NotchMe/Tray", isDirectory: true)
    }

    private func removeStoredFile(at path: String) {
        let root = shelfStorageDirectory.standardizedFileURL.path + "/"
        let candidate = URL(fileURLWithPath: path).standardizedFileURL
        guard candidate.path.hasPrefix(root) else { return }
        try? FileManager.default.removeItem(at: candidate)
    }

    private nonisolated static func isSafeWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return url.host != nil
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}

private struct CaptureSessionBox: @unchecked Sendable {
    let value: AVCaptureSession
}

@MainActor
private final class CameraManager: ObservableObject {
    @Published private(set) var session: AVCaptureSession?
    @Published private(set) var status = "Kamera belum dimulai."
    @Published private(set) var needsPermission = false
    private let captureQueue = DispatchQueue(label: "dev.notchme.camera", qos: .userInitiated)

    func start() async {
        guard session == nil else { return }
        let authorization = AVCaptureDevice.authorizationStatus(for: .video)
        let allowed: Bool
        switch authorization {
        case .authorized:
            allowed = true
        case .notDetermined:
            allowed = await AVCaptureDevice.requestAccess(for: .video)
        default:
            allowed = false
        }

        guard allowed else {
            needsPermission = true
            status = "Izinkan akses kamera di System Settings → Privacy & Security → Camera."
            return
        }

        needsPermission = false
        status = "Menyiapkan kamera…"
        let box: CaptureSessionBox? = await withCheckedContinuation { continuation in
            captureQueue.async {
                continuation.resume(returning: Self.makeSession())
            }
        }
        guard let box else {
            status = "Kamera tidak tersedia atau gagal dimulai."
            return
        }
        session = box.value
        status = "Kamera aktif."
    }

    func stop() {
        guard let current = session else { return }
        session = nil
        status = "Kamera berhenti."
        let box = CaptureSessionBox(value: current)
        captureQueue.async { box.value.stopRunning() }
    }

    nonisolated private static func makeSession() -> CaptureSessionBox? {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .high
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            return nil
        }
        session.addInput(input)
        session.commitConfiguration()
        session.startRunning()
        return CaptureSessionBox(value: session)
    }
}

private struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> CameraPreviewHostView {
        CameraPreviewHostView(session: session)
    }

    func updateNSView(_ view: CameraPreviewHostView, context: Context) {
        view.previewLayer.session = session
    }
}

private final class CameraPreviewHostView: NSView {
    let previewLayer: AVCaptureVideoPreviewLayer

    init(session: AVCaptureSession) {
        previewLayer = AVCaptureVideoPreviewLayer(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        layer = previewLayer
        previewLayer.videoGravity = .resizeAspectFill
        if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        previewLayer.frame = bounds
    }
}

private struct CalendarEventItem: Identifiable {
    let id: String
    let title: String
    let start: Date
}

@MainActor
private final class CalendarManager: ObservableObject {
    @Published private(set) var events: [CalendarEventItem] = []
    @Published private(set) var status = "Buka tab Calendar untuk memuat acara."
    @Published private(set) var needsPermission = false
    private let eventStore = EKEventStore()

    func loadUpcomingEvents() async {
        let currentStatus = EKEventStore.authorizationStatus(for: .event)
        let hasAccess: Bool
        if #available(macOS 14.0, *) {
            hasAccess = currentStatus == .fullAccess || currentStatus == .authorized
        } else {
            hasAccess = currentStatus == .authorized
        }

        if hasAccess {
            fetchEvents()
            return
        }

        guard currentStatus == .notDetermined else {
            needsPermission = true
            status = "Akses kalender belum diizinkan."
            return
        }

        let granted: Bool
        if #available(macOS 14.0, *) {
            granted = (try? await Self.requestFullAccessToEvents()) ?? false
        } else {
            granted = await withCheckedContinuation { continuation in
                eventStore.requestAccess(to: .event) { allowed, _ in
                    continuation.resume(returning: allowed)
                }
            }
        }

        needsPermission = !granted
        if granted {
            fetchEvents()
        } else {
            status = "NotchMe belum mendapat izin kalender."
        }
    }

    @available(macOS 14.0, *)
    private nonisolated static func requestFullAccessToEvents() async throws -> Bool {
        let eventStore = EKEventStore()
        return try await eventStore.requestFullAccessToEvents()
    }

    private func fetchEvents() {
        let start = Date()
        guard let end = Calendar.current.date(byAdding: .day, value: 7, to: start) else { return }
        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        events = eventStore.events(matching: predicate)
            .sorted { $0.startDate < $1.startDate }
            .prefix(6)
            .map { CalendarEventItem(id: $0.eventIdentifier ?? UUID().uuidString, title: $0.title ?? "Acara", start: $0.startDate) }
        status = events.isEmpty ? "Tidak ada acara dalam 7 hari ke depan." : ""
        needsPermission = false
    }
}

private enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case position
    case modules
    case appearance
    case notifications
    case about

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .position: "Posisi"
        case .modules: "Modules"
        case .appearance: "Appearance"
        case .notifications: "Notifications"
        case .about: "About"
        }
    }

    var symbol: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .position: "move.3d"
        case .modules: "square.grid.2x2"
        case .appearance: "circle.lefthalf.filled"
        case .notifications: "bell.badge"
        case .about: "info.circle"
        }
    }
}

private struct SettingsView: View {
    @AppStorage("notchme.displayName") private var displayName = "Automatic"
    @AppStorage("notchme.hoverDelayMs") private var hoverDelayMs = 200
    @AppStorage("notchme.appearance.style") private var appearanceStyle = "bezel"
    @AppStorage("notchme.appearance.glass") private var glassAppearance = false
    @AppStorage("notchme.module.media") private var mediaEnabled = true
    @AppStorage("notchme.module.tray") private var trayEnabled = true
    @AppStorage("notchme.module.mirror") private var mirrorEnabled = true
    @AppStorage("notchme.module.calendar") private var calendarEnabled = true
    @AppStorage("notchme.module.notes") private var notesEnabled = true
    @AppStorage("notchme.module.tasks") private var tasksEnabled = true
    @AppStorage("notchme.module.stopwatch") private var stopwatchEnabled = true
    @AppStorage("notchme.notifications.enabled") private var notificationsEnabled = true
    @AppStorage("notchme.position.horizontal") private var bezelHorizontalOffset = 0.0
    @AppStorage("notchme.position.vertical") private var bezelVerticalOffset = 0.0
    @AppStorage("notchme.position.scale") private var bezelPanelScale = 1.0
    @AppStorage("notchme.position.island.horizontal") private var islandHorizontalOffset = 0.0
    @AppStorage("notchme.position.island.vertical") private var islandVerticalOffset = 0.0
    @AppStorage("notchme.position.island.scale") private var islandPanelScale = 1.0
    @State private var selectedSection: SettingsSection? = .general
    @State private var positionMode = "bezel"
    @State private var launchAtLoginEnabled = false
    @State private var loginError: String?
    @State private var notificationAccessGranted = NotificationMirror().hasAccessibilityAccess

    private var displayNames: [String] {
        ["Automatic"] + NSScreen.screens.map(\.localizedName)
    }

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $selectedSection) { section in
                Label(section.title, systemImage: section.symbol)
                    .tag(section)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 155, ideal: 180, max: 220)
        } detail: {
            Group {
                switch selectedSection ?? .general {
                case .general: generalSettings
                case .position: positionSettings
                case .modules: moduleSettings
                case .appearance: appearanceSettings
                case .notifications: notificationSettings
                case .about: aboutSettings
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle((selectedSection ?? .general).title)
        }
        .frame(minWidth: 680, minHeight: 460)
        .onAppear {
            launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
            notificationAccessGranted = NotificationMirror().hasAccessibilityAccess
            positionMode = appearanceStyle
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            notificationAccessGranted = NotificationMirror().hasAccessibilityAccess
        }
    }

    private var generalSettings: some View {
        Form {
            Picker("Display", selection: $displayName) {
                ForEach(displayNames, id: \.self) { name in Text(name).tag(name) }
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Hover delay")
                    Spacer()
                    Text("\(hoverDelayMs) ms").foregroundStyle(.secondary).monospacedDigit()
                }
                Slider(value: Binding(
                    get: { Double(hoverDelayMs) },
                    set: { hoverDelayMs = Int($0) }
                ), in: 100...600, step: 50)
            }
            Toggle("Buka NotchMe saat login", isOn: $launchAtLoginEnabled)
                .onChange(of: launchAtLoginEnabled) { enabled in
                    do {
                        if enabled { try SMAppService.mainApp.register() }
                        else { try SMAppService.mainApp.unregister() }
                        loginError = nil
                    } catch {
                        loginError = error.localizedDescription
                        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
                    }
                }
            if let loginError {
                Text(loginError).font(.caption).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
    }

    private var moduleSettings: some View {
        Form {
            Toggle("Media", isOn: $mediaEnabled)
            Toggle("File Tray", isOn: $trayEnabled)
            Toggle("Quick Mirror", isOn: $mirrorEnabled)
            Toggle("Calendar", isOn: $calendarEnabled)
            Toggle("Notes", isOn: $notesEnabled)
            Toggle("To-dos", isOn: $tasksEnabled)
            Toggle("Stopwatch", isOn: $stopwatchEnabled)
        }
        .formStyle(.grouped)
    }

    private var selectedHorizontalOffset: Binding<Double> {
        positionMode == "island" ? $islandHorizontalOffset : $bezelHorizontalOffset
    }

    private var selectedVerticalOffset: Binding<Double> {
        positionMode == "island" ? $islandVerticalOffset : $bezelVerticalOffset
    }

    private var selectedPanelScale: Binding<Double> {
        positionMode == "island" ? $islandPanelScale : $bezelPanelScale
    }

    private var positionSettings: some View {
        Form {
            Section("Mode yang diatur") {
                Picker("Mode", selection: $positionMode) {
                    Text("Blend with Bezel").tag("bezel")
                    Text("Dynamic Island").tag("island")
                }
                .pickerStyle(.segmented)
                Text("Setelan posisi/ukuran disimpan terpisah untuk tiap mode.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                positionPreview
                    .frame(height: 104)
                    .listRowInsets(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
            } header: {
                Text("Pratinjau langsung (\(positionMode == "island" ? "Dynamic Island" : "Blend with Bezel"))")
            }

            Section("Posisi panel") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Kiri / kanan")
                        Spacer()
                        Text(offsetLabel(selectedHorizontalOffset.wrappedValue))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: selectedHorizontalOffset, in: -300...300, step: 1)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Atas / bawah")
                        Spacer()
                        Text(offsetLabel(selectedVerticalOffset.wrappedValue))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: selectedVerticalOffset, in: -200...300, step: 1)
                    Text("Nilai positif menggeser panel ke bawah.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Ukuran") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Skala")
                        Spacer()
                        Text("\(Int((selectedPanelScale.wrappedValue * 100).rounded()))%")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: selectedPanelScale, in: 0.7...1.4, step: 0.05)
                }
            }

            HStack {
                Spacer()
                Button("Reset mode ini") {
                    if positionMode == "island" {
                        islandHorizontalOffset = 0
                        islandVerticalOffset = 0
                        islandPanelScale = 1
                    } else {
                        bezelHorizontalOffset = 0
                        bezelVerticalOffset = 0
                        bezelPanelScale = 1
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var positionPreview: some View {
        GeometryReader { geometry in
            let scale = CGFloat(selectedPanelScale.wrappedValue)
            let panelWidth = min(260 * scale, geometry.size.width - 16)
            let panelHeight = 76 * scale
            let centerX = geometry.size.width / 2 + CGFloat(selectedHorizontalOffset.wrappedValue) * 0.22
            let top = min(max(2, 8 + CGFloat(selectedVerticalOffset.wrappedValue) * 0.12), geometry.size.height - panelHeight - 2)

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(LinearGradient(
                        colors: [Color(red: 0.14, green: 0.17, blue: 0.23), Color(red: 0.075, green: 0.09, blue: 0.13)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(.black)
                    .frame(width: 76, height: 14)
                    .position(x: geometry.size.width / 2, y: 5)

                positionPreviewPanel(width: panelWidth, height: panelHeight)
                    .position(x: centerX, y: top + panelHeight / 2)

                Circle()
                    .fill(Color.cyan.opacity(0.82))
                    .frame(width: 3, height: 3)
                    .position(x: centerX, y: top + 5)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))
        }
    }

    private func positionPreviewPanel(width: CGFloat, height: CGFloat) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text("✦  Nook")
                    .font(.system(size: 7, weight: .semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.13), in: Capsule())
                Text("▱  Tray")
                    .font(.system(size: 7, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
            }

            HStack(spacing: 5) {
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.pink.opacity(0.75))
                        .frame(width: 24, height: 31)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Media")
                        Text("Now Playing")
                            .fontWeight(.semibold)
                    }
                    .font(.system(size: 6))
                    .lineLimit(1)
                }
                Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 31)
                VStack(spacing: 3) {
                    HStack {
                        Text("Dec").font(.system(size: 10, weight: .bold))
                        Spacer()
                        Text("M   T   W   T   F   S   S")
                            .font(.system(size: 5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Text("30   1   2   3   4   5   6")
                        .font(.system(size: 7, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.8))
                }
                Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 31)
                Image(systemName: "web.camera.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.white.opacity(0.1), in: Circle())
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .frame(width: width, height: height, alignment: .top)
        .foregroundStyle(.white)
        .background {
            UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 16, bottomTrailingRadius: 16, topTrailingRadius: 0)
                .fill(.black)
        }
        .clipped()
    }

    private func offsetLabel(_ value: Double) -> String {
        let rounded = Int(value.rounded())
        return rounded > 0 ? "+\(rounded) pt" : "\(rounded) pt"
    }

    private var appearanceSettings: some View {
        Form {
            Picker("Saat kursor menyentuh notch", selection: $appearanceStyle) {
                Label("Blend with Bezel", systemImage: "rectangle.topthird.inset.filled").tag("bezel")
                Label("Dynamic Island", systemImage: "capsule").tag("island")
            }
            Toggle("Glass material", isOn: $glassAppearance)
            Text("Bezel menyatu dengan notch MacBook. Dynamic Island tampil sebagai pill terpisah dengan bayangan.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    private var notificationSettings: some View {
        Form {
            Section("Notifikasi di notch") {
                Toggle("Tampilkan banner notifikasi di NotchMe", isOn: $notificationsEnabled)
                Text("NotchMe membaca banner yang sedang tampil lewat Aksesibilitas. Isi notifikasi diproses lokal dan tidak disimpan.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Image(systemName: notificationAccessGranted ? "checkmark.circle.fill" : "lock.fill")
                        .foregroundStyle(notificationAccessGranted ? .green : .secondary)
                    Text(notificationAccessGranted ? "Akses Aksesibilitas aktif" : "Akses Aksesibilitas diperlukan")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Minta akses") {
                        NotificationMirror.requestSystemAccessibilityAccess()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            notificationAccessGranted = NotificationMirror().hasAccessibilityAccess
                        }
                    }
                    Button("Buka Pengaturan Sistem") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
            }

            Section("Notifikasi bawaan macOS") {
                Text("macOS tidak mengizinkan aplikasi biasa memblokir/menyembunyikan banner notifikasi sistem aplikasi lain secara otomatis. Untuk menghindari notif dobel, ubah gaya notifikasi app di System Settings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Buka Pengaturan Notifikasi Sistem") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Text("Tips: pilih aplikasi (WhatsApp, Messages, dll) lalu set Alerts/Banners ke None, atau matikan sementara saat ingin pakai NotchMe saja.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var aboutSettings: some View {
        VStack(spacing: 8) {
            Image(systemName: "sparkle")
                .font(.system(size: 30, weight: .light))
            Text("NotchMe")
                .font(.system(size: 20, weight: .semibold))
            Text("Versi 0.1 · Gratis dan open-source")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text("Lokal di Mac. Tanpa akun, analytics, atau server.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct StopwatchButtonStyle: ButtonStyle {
    var primary = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(primary ? 1 : 0.78))
            .padding(.horizontal, primary ? 15 : 10)
            .padding(.vertical, 10)
            .background {
                if primary {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(LinearGradient(colors: [Color.blue.opacity(0.86), Color.purple.opacity(0.78)], startPoint: .topLeading, endPoint: .bottomTrailing))
                } else {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.white.opacity(0.075))
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(.white.opacity(primary ? 0.18 : 0.07), lineWidth: 1)
            }
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct PillButtonStyle: ButtonStyle {
    var secondary = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white.opacity(secondary ? 0.75 : 1))
            .padding(.horizontal, 18)
            .padding(.vertical, 9)
            .background(.white.opacity(secondary ? 0.09 : 0.18), in: Capsule())
            .opacity(configuration.isPressed ? 0.72 : 1)
    }
}
