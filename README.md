# NotchMe

<p align="center">
  <img src="./NotchMe.svg" alt="NotchMe icon" width="96">
</p>

<h1 align="center">Make the Mac notch useful.</h1>

<p align="center">
  <strong>A compact, privacy-conscious macOS control center built around the hardware notch.</strong>
</p>

<p align="center">
  <a href="https://github.com/imaj2793/NotchMe/releases/latest">
    <img src="https://img.shields.io/github/v/release/imaj2793/NotchMe?style=flat-square&label=Release" alt="Latest release">
  </a>
  <img src="https://img.shields.io/badge/macOS-13%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="macOS 13+">
  <img src="https://img.shields.io/badge/Swift-6-orange?style=flat-square&logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="MIT License">
</p>

<p align="center">
  <img src="./assets/notchme-nook.png" alt="NotchMe Nook dengan tampilan Bezel" width="100%">
</p>

NotchMe mengubah notch Mac menjadi area live activity yang ringkas dan workspace bergaya Bezel. Buka panel melalui hover, klik menu bar, atau pintasan global—tanpa memindahkan notifikasi atau kontrol penting dari alur kerja utama.

## Pratinjau

<p align="center">
  <img src="./assets/notchme-media.png" alt="NotchMe live activity saat media diputar" width="49%">
  &nbsp;
  <img src="./assets/notchme-tray.png" alt="NotchMe Tray untuk menyimpan file dan AirDrop" width="49%">
</p>

| Live media notch | File Tray |
|---|---|
| Menampilkan artwork, judul lagu, dan visualizer saat media diputar. | Menyimpan file yang diseret ke notch dengan akses Quick Look, Share, dan AirDrop. |

## Highlight

| | |
|---|---|
| **Media controls** | Metadata lagu, artwork, seeking, playback, lyric sinkron, dan visualizer audio |
| **Live activity** | State notch menjadi capsule saat Apple Music atau Spotify aktif |
| **Smart Tray** | Simpan file, tautan, dan teks untuk diambil kembali dengan cepat |
| **Quick Mirror** | Aktifkan kamera hanya saat tab Mirror sedang digunakan |
| **Local Calendar** | Tampilkan event tujuh hari ke depan dengan izin macOS |
| **Bezel & Island** | Pilih shell horizontal yang menyatu dengan bezel atau panel Island terpisah |
| **Privacy first** | Berjalan lokal, tanpa akun, analytics, atau server mandiri |

## Tampilan di atas

Panel Bezel menjaga tata letak tetap ringkas di bawah kamera:

- **Kiri:** media aktif, artwork, progress, dan kontrol playback
- **Tengah:** kalender dan agenda lokal
- **Kanan:** Quick Mirror dan kontrol kamera
- **Collapsed state:** hardware notch menjadi live-activity capsule

Screenshot di atas menunjukkan tampilan aktual NotchMe pada macOS.

## Fitur

- Panel SwiftUI/AppKit non-aktif pada level status bar.
- Deteksi notch otomatis lewat area geometris `NSScreen`; fallback ke pill atas tengah pada display tanpa notch.
- Pemilihan display, repositioning otomatis, dan dukungan perubahan parameter layar.
- Hover 200 ms, auto-close 250 ms, panel pinning, outside-click dismiss, dan global hotkey <kbd>⌥</kbd><kbd>⌘</kbd><kbd>N</kbd>.
- Tampilan **Bezel** dan **Island**, serta pilihan glass/classic appearance.
- Apple Music dan Spotify: metadata, artwork, seek, kontrol playback, lyric LRCLIB sinkron, fallback lirik statis, dan offset ±0.5 detik.
- Tray mendukung drag-and-drop file, web link, dan teks; file dapat dibuka dengan Quick Look, Share/AirDrop, atau dihapus.
- Stopwatch lengkap dengan start, pause, reset, lap, split, dan total.
- Settings untuk display target, hover delay, visibilitas modul, appearance, dan launch at login.
- Pindah antara modul tanpa meninggalkan shell Bezel.

## Instalasi

### DMG

1. Unduh `NotchMe-v*.dmg` dari [GitHub Releases](https://github.com/imaj2793/NotchMe/releases/latest).
2. Buka DMG dan seret `NotchMe.app` ke folder **Applications**.
3. Keluarkan DMG, lalu buka NotchMe dari Applications.
4. Saat macOS menampilkan peringatan aplikasi belum dikenali, klik kanan aplikasi, pilih **Open**, lalu konfirmasi.

> [!IMPORTANT]
> Build saat ini tidak dinotarisasi. Unduh hanya dari GitHub Releases resmi atau Cask dari repository ini.

### Homebrew

```sh
brew tap --custom-remote imaj2793/notchme https://github.com/imaj2793/NotchMe.git
brew trust --cask imaj2793/notchme/notchme
brew install --cask imaj2793/notchme/notchme
```

Tap harus selesai sebelum trust atau instalasi Cask. Upgrade dengan:

```sh
brew update
brew upgrade --cask imaj2793/notchme/notchme
```

## Persyaratan

- macOS 13 (Ventura) atau lebih baru
- Mac dengan atau tanpa hardware notch
- Apple silicon atau Intel

Beberapa fitur membutuhkan izin tambahan:

| Fitur | Izin | Perilaku |
|---|---|---|
| Kalender | Calendar | Membaca event lokal tujuh hari ke depan |
| Kamera | Camera | Kamera hanya dibuka saat tab Mirror aktif |
| Visualizer audio | Microphone / Audio Recording | Membaca level proses pemain yang dipilih di macOS 14.2+; audio tidak direkam atau disimpan |

## Pengembangan

### Jalankan lewat Swift Package Manager

```sh
git clone https://github.com/imaj2793/NotchMe.git
cd NotchMe
swift run NotchMe
```

Atau buka `Package.swift` di Xcode.

### Build app bundle

```sh
swift build
./Scripts/package-app.sh
```

Untuk membuat installer DMG lokal:

```sh
./Scripts/make-dmg.sh
```

Hasil installer tersedia di `build/NotchMe-Installer.dmg`.

## Release

Push tag versi untuk memulai workflow GitHub Actions dan menerbitkan universal app, DMG, serta checksum SHA-256:

```sh
git tag v0.1.0
git push origin v0.1.0
```

Workflow membangun aplikasi untuk Apple silicon dan Intel. Build menggunakan ad-hoc signing dan tidak dinotarisasi sehingga macOS dapat menampilkan konfirmasi saat pertama kali dibuka.

## Privasi

NotchMe tidak memerlukan akun, analytics, atau backend. Metadata Apple Music/Spotify dibaca melalui AppleScript dictionary. Saat pencarian lirik diperlukan, judul, artis, album, dan durasi dikirim ke LRCLIB; hasil lirik disimpan secara lokal di Application Support.

## Kontribusi

Kontribusi sangat diterima. Untuk perubahan UI yang besar, terapkan format visual yang sudah ada agar panel tetap ringkas dan konsisten. Sertakan langkah reproduksi dan tangkapan layar untuk bug visual.

## Lisensi

Didistribusikan di bawah lisensi [MIT](./LICENSE). Copyright (c) 2026 NotchMe contributors.
