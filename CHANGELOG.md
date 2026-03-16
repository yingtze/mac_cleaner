# Changelog

Semua perubahan penting pada proyek ini didokumentasikan di file ini.

Format mengacu pada [Keep a Changelog](https://keepachangelog.com/id/1.0.0/),
dan proyek ini mengikuti [Semantic Versioning](https://semver.org/lang/id/).

---

## [4.0.0] — 2025-07-01

### ✨ Ditambahkan
- **Port lengkap ke Swift** dari versi Go sebelumnya (`mac_cleaner_v4.go`) — tidak ada dependensi eksternal, hanya Swift stdlib + Foundation.
- **Rules Engine berbasis YAML** (`~/.mac-cleaner-rules.yaml`) — pengguna bisa mendefinisikan aturan kustom berdasarkan `path_contains`, `min_age_days`, `min_size_mb`, dan `extensions`.
- **Deteksi cache iCloud** (`--icloud`) — memindai direktori CloudStorage, bird daemon cache, placeholder `.icloud`, dan iCloud Trash, lalu menampilkan laporan per kategori tanpa menghapus file.
- **Parallel scan** menggunakan `DispatchQueue` + `DispatchSemaphore` (concurrency 6) untuk performa pemindaian yang lebih cepat.
- **Progress bar** real-time saat scanning berlangsung.
- **Top-20 cache offenders** (`--top`) — menampilkan direktori cache terbesar secara terurut.
- **LaunchAgent scheduler** (`--install-agent` / `--remove-agent`) — auto-clean mingguan via `com.mac.cleaner.plist`.
- **Mode interaktif** (tanpa flag) dengan landing page berbasis menu TUI (teks).
- **Output JSON** (`--json`) untuk integrasi dengan pipeline otomasi.
- **Flag `--min-age N`** untuk menyaring file berdasarkan usia minimum (hari).
- **Mode `--auto`** untuk eksekusi non-interaktif oleh LaunchAgent.
- **Template rules default** di-generate otomatis via `--init-rules`, mencakup: Xcode DerivedData, Homebrew bottle cache, npm cache, pip cache, dan Gradle cache.

### 🔒 Keamanan & Perlindungan
- Pemeriksaan berlapis sebelum penghapusan: path sistem dilindungi, symlink dilewati, file milik UID lain dilewati, file yang sedang dibuka (via `lsof`) dilewati, dan file bertanda *immutable* dilewati.
- File yang dimodifikasi dalam 1 jam terakhir otomatis dilewati.
- File yang dikarantina macOS (unduhan internet) dilewati.
- **Penghapusan ke Trash** (bukan permanent delete) — file selalu bisa dipulihkan.
- Proteksi terhadap path sistem kritis: `/System`, `/usr`, `/bin`, `/sbin`, `/var/db`.

### 🏗️ Perubahan Arsitektur
- Satu file sumber tunggal (`mac_cleaner_v4.swift`) — kompilasi langsung dengan `swiftc`.
- Parser YAML ditulis sendiri (tanpa library pihak ketiga) untuk menjaga zero-dependency.
- Logging ke `~/mac-cleaner.log` dengan format `timestamp | action | path | size`.

---

## [3.x] — (Go Implementation)

Versi sebelumnya diimplementasikan dalam bahasa Go (`mac_cleaner_v4.go`).
Versi Swift ini adalah port penuh dengan fitur yang setara beserta tambahan di atas.

---

> **Catatan:** File ini diperbarui secara manual. Untuk melihat riwayat commit secara lengkap, gunakan `git log`.
