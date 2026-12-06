import AppKit
import SwiftUI

@main
struct NotchMeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published var isExpanded = false
    @Published private(set) var pillSize = NSSize(width: 190, height: 38)
    private var panel: NSPanel?
    private var statusItem: NSStatusItem?
    private var hoverWorkItem: DispatchWorkItem?
    private var collapseWorkItem: DispatchWorkItem?
    private var screenObserver: NSObjectProtocol?
    private var selectedScreen: NSScreen?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "NotchMe")
        statusItem.button?.toolTip = "NotchMe — buka panel notch"
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Buka NotchMe", action: #selector(showNook), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Keluar dari NotchMe", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
        self.statusItem = statusItem

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 190, height: 38),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .utilityWindow
        panel.contentView = NSHostingView(rootView: NotchView(controller: self))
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
    }

    func setExpanded(_ expanded: Bool) {
        hoverWorkItem?.cancel()
        collapseWorkItem?.cancel()
        guard isExpanded != expanded else { return }
        isExpanded = expanded
        positionPanel()
    }

    func pointerEntered() {
        collapseWorkItem?.cancel()
        guard !isExpanded else { return }
        let work = DispatchWorkItem { [weak self] in self?.setExpanded(true) }
        hoverWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    func pointerExited() {
        hoverWorkItem?.cancel()
        guard isExpanded else { return }
        let work = DispatchWorkItem { [weak self] in self?.setExpanded(false) }
        collapseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    @objc private func showNook() {
        setExpanded(true)
        panel?.orderFrontRegardless()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func positionPanel() {
        guard let panel else { return }
        let screens = NSScreen.screens
        let screenWithNotch = screens.first(where: { Self.notchGap(on: $0) != nil })
        let pointerScreen = screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
        let screen = screenWithNotch ?? selectedScreen.flatMap { old in screens.first(where: { $0 === old }) }
            ?? NSScreen.main ?? pointerScreen ?? screens.first
        guard let screen else { return }
        selectedScreen = screen

        let detected = Self.notchGap(on: screen)
        let collapsed = detected.map { NSSize(width: max(150, $0.width), height: max(32, screen.safeAreaInsets.top)) }
            ?? NSSize(width: 190, height: 38)
        pillSize = collapsed
        let size = isExpanded ? NSSize(width: 430, height: 390) : collapsed
        let screenFrame = screen.frame
        let centerX = detected?.midX ?? screenFrame.midX
        let origin = NSPoint(
            x: centerX - size.width / 2,
            y: screenFrame.maxY - size.height
        )
        panel.setFrame(NSRect(origin: origin, size: size), display: true, animate: isExpanded)
    }

    private static func notchGap(on screen: NSScreen) -> NSRect? {
        guard let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea,
              left.maxX < right.minX else { return nil }
        return NSRect(x: left.maxX, y: screen.frame.maxY - screen.safeAreaInsets.top,
                      width: right.minX - left.maxX, height: screen.safeAreaInsets.top)
    }
}

private enum NookSection: String, CaseIterable, Identifiable {
    case home = "Nook"
    case notes = "Notes"
    case tasks = "To-dos"
    case focus = "Focus"
    case tray = "Tray"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .home: "square.grid.2x2.fill"
        case .notes: "note.text"
        case .tasks: "checklist"
        case .focus: "timer"
        case .tray: "tray"
        }
    }
}

struct NotchView: View {
    @ObservedObject var controller: AppDelegate
    @AppStorage("notchme.notes") private var notes = ""
    @AppStorage("notchme.tasks") private var savedTasks = ""
    @State private var section: NookSection = .home
    @State private var newTask = ""
    @State private var focusSeconds = 25 * 60
    @State private var focusDeadline: Date?
    @State private var clipboardText = ""

    private var tasks: [String] {
        savedTasks.split(separator: "\n").map(String.init)
    }

    var body: some View {
        VStack(spacing: 0) {
            if controller.isExpanded {
                expandedNook
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            } else {
                notchPill
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(.spring(response: 0.3, dampingFraction: 0.82), value: controller.isExpanded)
        .onHover { inside in
            if inside { controller.pointerEntered() }
            else { controller.pointerExited() }
        }
    }

    private var notchPill: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
            Text("NotchMe")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
        }
        .frame(width: controller.pillSize.width, height: controller.pillSize.height)
        .background(.black, in: UnevenRoundedRectangle(bottomLeadingRadius: 16, bottomTrailingRadius: 16))
        .contentShape(Rectangle())
        .onTapGesture { controller.setExpanded(true) }
    }

    private var expandedNook: some View {
        VStack(spacing: 14) {
            HStack {
                HStack(spacing: 7) {
                    Image(systemName: "sparkle")
                    Text("NotchMe")
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                Spacer()
                Button {
                    controller.setExpanded(false)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Tutup NotchMe")
            }

            HStack(spacing: 5) {
                ForEach(NookSection.allCases) { item in
                    Button {
                        section = item
                    } label: {
                        Image(systemName: item.symbol)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(section == item ? .white : .white.opacity(0.48))
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(section == item ? .white.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                    .help(item.rawValue)
                }
            }

            Group {
                switch section {
                case .home: homeContent
                case .notes: notesContent
                case .tasks: tasksContent
                case .focus: focusContent
                case .tray: trayContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(16)
        .frame(width: 430, height: 390)
        .background(
            RoundedRectangle(cornerRadius: 25, style: .continuous)
                .fill(.black.opacity(0.96))
                .overlay(RoundedRectangle(cornerRadius: 25, style: .continuous).stroke(.white.opacity(0.1), lineWidth: 1))
        )
        .shadow(color: .black.opacity(0.3), radius: 24, y: 12)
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
                infoCard(title: "Focus", value: focusDeadline == nil ? "Siap mulai" : "Sedang berjalan", symbol: "timer")
            }
            infoCard(title: "Notes", value: notes.isEmpty ? "Belum ada catatan" : String(notes.prefix(54)), symbol: "note.text")
        }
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
                .padding(8)
                .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var tasksContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("To-dos", subtitle: "Daftar tugas tersimpan di perangkat")
            HStack(spacing: 8) {
                TextField("Tambah tugas…", text: $newTask)
                    .textFieldStyle(.plain)
                    .padding(10)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                    .onSubmit(addTask)
                Button(action: addTask) {
                    Image(systemName: "plus")
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
            ScrollView {
                VStack(spacing: 6) {
                    ForEach(Array(tasks.enumerated()), id: \.offset) { index, task in
                        HStack(spacing: 9) {
                            Image(systemName: "circle")
                                .foregroundStyle(.white.opacity(0.48))
                            Text(task)
                                .foregroundStyle(.white.opacity(0.9))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                var updated = tasks
                                updated.remove(at: index)
                                savedTasks = updated.joined(separator: "\n")
                            } label: {
                                Image(systemName: "xmark")
                                    .foregroundStyle(.white.opacity(0.4))
                            }
                            .buttonStyle(.plain)
                        }
                        .font(.system(size: 12))
                        .padding(9)
                        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
                    }
                }
            }
        }
    }

    private var focusContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionHeading("Focus timer", subtitle: "Sesi fokus 25 menit")
            Spacer(minLength: 0)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = max(0, focusDeadline.map { Int($0.timeIntervalSince(context.date)) } ?? focusSeconds)
                Text(String(format: "%02d:%02d", remaining / 60, remaining % 60))
                    .font(.system(size: 56, weight: .light, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .onChange(of: remaining) { value in
                        if value == 0 { focusDeadline = nil; focusSeconds = 25 * 60 }
                    }
            }
            HStack(spacing: 10) {
                Button(focusDeadline == nil ? "Mulai" : "Jeda") {
                    if let deadline = focusDeadline {
                        focusSeconds = max(0, Int(deadline.timeIntervalSinceNow))
                        focusDeadline = nil
                    } else {
                        focusDeadline = .now.addingTimeInterval(TimeInterval(focusSeconds))
                    }
                }
                .buttonStyle(PillButtonStyle())
                Button("Reset") {
                    focusDeadline = nil
                    focusSeconds = 25 * 60
                }
                .buttonStyle(PillButtonStyle(secondary: true))
            }
            .frame(maxWidth: .infinity)
            Spacer(minLength: 0)
        }
    }

    private var trayContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeading("Tray & Clipboard", subtitle: "Akses cepat ke file dan teks")
            infoCard(title: "File tray", value: "Area simpan file sementara akan ditambahkan di iterasi berikutnya.", symbol: "tray")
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
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func sectionHeading(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
            Text(subtitle).font(.system(size: 11)).foregroundStyle(.white.opacity(0.5))
        }
    }

    private func addTask() {
        let trimmed = newTask.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        savedTasks = (tasks + [trimmed]).joined(separator: "\n")
        newTask = ""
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
