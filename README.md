# NotchMe

NotchMe is a free, open-source macOS notch companion. Its notch shape, display geometry, and panel frame handling.

## Install

1. Download the latest `NotchMe-v*.dmg` from [GitHub Releases](https://github.com/imaj2793/NotchMe/releases/latest).
2. Open the DMG and drag `NotchMe.app` to the `Applications` shortcut.
3. Eject the DMG, then open NotchMe from Applications. It appears as a menu bar app.
4. If macOS blocks the first launch, Control-click `NotchMe.app`, choose **Open**, then confirm.

NotchMe is currently not notarized, so macOS may show a security warning on first launch. Only open DMGs downloaded from the official releases page.

### Homebrew

Install the Cask from this repository's tap:

```sh
brew tap --custom-remote imaj2793/notchme https://github.com/imaj2793/NotchMe.git
brew trust --cask imaj2793/notchme/notchme
brew install --cask imaj2793/notchme/notchme
```

Wait for the tap command to finish successfully before trusting or installing the Cask. Keep the custom repository URL; the default `homebrew-notchme` repository does not exist.

New tagged releases update the Cask version and checksum automatically. To upgrade:

```sh
brew update
brew upgrade --cask imaj2793/notchme/notchme
```

## Included so far

- SwiftUI and AppKit non-activating panel at `.statusBar` level.
- Reads notch geometry from `NSScreen.auxiliaryTopLeftArea` and `auxiliaryTopRightArea`; uses a centered top pill on displays without a notch.
- Prefers a connected display with a notch and recalculates placement when display parameters change.
- Hover opens after 200 ms; leaving the panel closes it after 250 ms. Clicking the status item menu can open it directly.
- Pin the panel open, dismiss it with an outside click, or toggle it globally with ⌥⌘N.
- Choose a seamless black bezel treatment or a separate Dynamic Island pill from the expanded panel or Settings. In Bezel mode, the compact horizontal workspace sits below the camera safe area, while the hover target above stays transparent.
- App runs as an accessory app and provides a menu bar item for opening and quitting.
- Media panel for Apple Music and Spotify with track metadata, album artwork, progress seeking, playback controls, and synced lyrics. While a track plays, NotchMe looks up its lyrics from LRCLIB and follows synced LRC timestamps against the live playback clock; the current track's title, artist, album, and duration are sent to that service for matching. Lyrics are cached in Application Support, with ±0.5-second offset controls and a static fallback for plain lyrics. In Bezel mode, NotchMe checks the selected player while the app runs to drive its live media activity. On macOS 14.2+, its compact audio visualizer reads levels from the selected player's Core Audio process tap after the user grants Audio Recording access; analysis stays local and no samples are saved. Media metadata uses the players' AppleScript dictionaries, avoiding private MediaRemote APIs.
- Tray shelf accepts dropped files, web links, and text; file copies persist in NotchMe's Application Support folder, while links and text stay in the local preferences store. Files support Quick Look, Share/AirDrop, and removal.
- Quick Mirror opens the selected camera only while its tab is visible and stops the session when the tab changes or the Nook closes.
- Calendar tab reads the next seven days of local macOS Calendar events after the user grants access.
- Settings include display targeting, adjustable hover delay, module visibility, glass/classic appearance, and launch-at-login registration.
- Stopwatch replaces the focus timer and includes start, pause, reset, and lap split/total times.
- macOS 13+ deployment target; intended for Intel and Apple silicon.

## Run

Open `Package.swift` in Xcode, or run `swift run NotchMe` with Swift Package Manager. To assemble a basic `.app` bundle after building, run `Scripts/package-app.sh`.

## Release DMG

Pushing a version tag such as `v0.1.0` starts the GitHub Actions release workflow. It builds a universal app and publishes a versioned DMG and SHA-256 checksum to GitHub Releases. No Apple Developer certificate or GitHub secrets are required. The app is ad-hoc signed, not notarized, so macOS may require confirmation the first time it is opened.

Push a tag to create a release:

```sh
git tag v0.1.0
git push origin v0.1.0
```

Download the DMG from the GitHub Releases page. To create and share a DMG locally instead, run:

```sh
./Scripts/package-app.sh
./Scripts/make-dmg.sh
```

The local installer is created at `build/NotchMe-Installer.dmg`.

## Feature roadmap

1. Browser media players and improved cover-art support for Spotify.
2. Release polish and optional integrations.

The app is designed to work locally without accounts, analytics, or a server. Each integration will request only the macOS permission it needs.
