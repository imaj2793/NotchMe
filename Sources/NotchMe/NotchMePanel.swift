import AppKit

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
