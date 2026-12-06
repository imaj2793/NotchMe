import AppKit

/// Display geometry used to align the panel with the physical camera cutout.
/// Adapted from `NotchGeometry` in Atoll, Copyright (c) 2026 Rut Mehta, MIT.
struct NotchMeGeometry: Equatable {
    var screenFrame: CGRect
    var notchSize: CGSize
    var hasHardwareNotch: Bool

    var notchFrame: CGRect {
        CGRect(
            x: screenFrame.midX - notchSize.width / 2,
            y: screenFrame.maxY - notchSize.height,
            width: notchSize.width,
            height: notchSize.height
        )
    }

    static func forScreen(_ screen: NSScreen) -> NotchMeGeometry {
        let frame = screen.frame
        let topInset = screen.safeAreaInsets.top
        if topInset > 0 {
            let width: CGFloat
            if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
                width = max(0, frame.width - left.width - right.width)
            } else {
                width = 200
            }
            return NotchMeGeometry(
                screenFrame: frame,
                notchSize: CGSize(width: width, height: topInset),
                hasHardwareNotch: true
            )
        }

        let menuBarHeight = max(0, frame.maxY - screen.visibleFrame.maxY)
        return NotchMeGeometry(
            screenFrame: frame,
            notchSize: CGSize(width: 196, height: max(24, min(menuBarHeight, 38))),
            hasHardwareNotch: false
        )
    }
}
