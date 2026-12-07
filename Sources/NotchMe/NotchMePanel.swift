import AppKit
import UniformTypeIdentifiers
import SwiftUI

/// Borderless notch panel that may overlap the menu bar and hardware notch.
/// Adapted from `NotchPanel` in Atoll, Copyright (c) 2026 Rut Mehta, MIT.
@MainActor
final class NotchMePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Keep the notch panel anchored to the screen edge rather than clamping it
    /// into the visible desktop area below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Hosting view that reliably accepts file drags for the notch panel.
/// SwiftUI's onDrop can miss drops on a borderless panel at the screen edge,
/// so we handle drags at the AppKit level and forward them into the app.
@MainActor
final class NotchDropHostingView<Content: View>: NSHostingView<Content> {
    var onDragEntered: (() -> Void)?
    var onDragExited: (() -> Void)?
    var onPerformDrag: ((NSPasteboard) -> Bool)?

    private let acceptedTypes: [NSPasteboard.PasteboardType] = [
        .fileURL,
        .URL,
        .string
    ]

    required init(rootView: Content) {
        super.init(rootView: rootView)
        registerForDraggedTypes(acceptedTypes)
        wantsLayer = true
    }

    @MainActor required dynamic init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard hasAcceptableItem(sender) else { return [] }
        onDragEntered?()
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        hasAcceptableItem(sender) ? .copy : []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        onDragExited?()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let handled = onPerformDrag?(sender.draggingPasteboard) ?? false
        if handled { onDragExited?() }
        return handled
    }

    private func hasAcceptableItem(_ sender: NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        if pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: false]) {
            return true
        }
        return pb.availableType(from: acceptedTypes) != nil
    }
}
