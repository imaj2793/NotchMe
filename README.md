# NotchMe

NotchMe is a free, open-source macOS notch companion. It is an independent implementation inspired by the general idea of putting quick tools near the MacBook camera area; it does not use NotchNook branding, assets, or code.

## Sprint 1 foundation

- SwiftUI and AppKit non-activating panel at `.statusBar` level.
- Reads notch geometry from `NSScreen.auxiliaryTopLeftArea` and `auxiliaryTopRightArea`; uses a centered top pill on displays without a notch.
- Prefers a connected display with a notch and recalculates placement when display parameters change.
- Hover opens after 200 ms; leaving the panel closes it after 250 ms. Clicking the status item menu can open it directly.
- App runs as an accessory app and provides a menu bar item for opening and quitting.
- macOS 13+ deployment target; intended for Intel and Apple silicon.

## Run

Open `Package.swift` in Xcode, or run `swift run NotchMe` with Swift Package Manager. To assemble a basic `.app` bundle after building, run `Scripts/package-app.sh`.

## Feature roadmap

1. Media metadata and transport controls for Apple Music, Spotify, and browser players.
2. Temporary file shelf with drag-in/out, Quick Look, share, and remove actions.
3. Quick Mirror with explicit camera permission and automatic session shutdown.
4. Calendar, system HUD, settings, launch-at-login, and release packaging.

The app is designed to work locally without accounts, analytics, or a server. Each integration will request only the macOS permission it needs.
