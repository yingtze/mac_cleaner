# Changelog

Semua perubahan penting pada proyek ini didokumentasikan di file ini.

Format mengacu pada [Keep a Changelog](https://keepachangelog.com/id/1.0.0/),
dan proyek ini mengikuti [Semantic Versioning](https://semver.org/lang/id/).

---

## [4.1.0] — 2025-07-15

### 🐛 Bug Fix
- **`moveToTrash` — trailing dot saat ekstensi kosong (#1)**
  File tanpa ekstensi (misal `lockfile`) menghasilkan nama duplikat `lockfile_.0` di Trash. Sekarang ditangani eksplisit: `lockfile_1`, `lockfile_2`, dst.

- **`autoClean` — double-count pada loop maxPerRun (#2)**
  Variabel `count` dihitung walau `moveToTrash` gagal, sehingga batas 500 bisa habis sebelum 500 file benar-benar terhapus. Diganti dengan `.prefix(maxPerRun)` pada array kandidat.

- **`diskUsedPct` — pembagian dengan nilai nol (#3)**
  Jika `attributesOfFileSystem` mengembalikan `nil`, fallback `?? 1` menghasilkan `usedPct ≈ 100%` yang menyesatkan. Sekarang menggunakan `guard total > 0` dan mengembalikan `DiskInfo` kosong jika data tidak tersedia.

### ✨ Perbaikan & Refactor
- **`neverRegex` — hapus `try!` di top-level (#4)**
  `try!` tanpa pesan jelas akan crash jika pattern berubah. Diganti dengan lazy initializer yang memanggil `fatalError` bermakna.

- **`DiskInfo` — gabung 3 syscall menjadi 1 (#5)**
  `diskFreeGB()`, `diskTotalGB()`, dan `diskUsedPct()` sebelumnya masing-masing memanggil `attributesOfFileSystem` secara terpisah. Kini digabung dalam `struct DiskInfo` dan fungsi tunggal `diskInfo()`.

- **`fmtSize` — tangani nilai negatif (#6)**
  Tambahkan `guard bytes >= 0` untuk menghindari output tidak masuk akal jika terjadi overflow pada kalkulasi ukuran file.

- **`fmtComma` — `NumberFormatter` jadi `static` (#7)**
  `NumberFormatter` sebelumnya dibuat ulang setiap pemanggilan (mahal karena parsing locale). Diangkat ke level file sebagai `private let` — `static let` hanya valid di dalam type di Swift, tidak di free function.

- **`rulesStatusString` — hapus nomor menu hardcoded (#8)**
  Teks `"run option 7"` diganti `"gunakan --init-rules"` agar tidak basi jika urutan menu berubah.

- **`logAction` — thread-safe via serial `DispatchQueue` (#9)**
  `logHandle.write()` sebelumnya dipanggil dari banyak thread concurrent di `scanTargets`. Sekarang semua penulisan log dijadwalkan via `logQueue` (serial) untuk menghindari race condition. Entry point juga menambahkan `logQueue.sync { logHandle?.closeFile() }` agar semua log async selesai ditulis sebelum proses berhenti.

### 📁 Perubahan Nama File
- Nama file sumber diubah dari `mac_cleaner_v4.swift` menjadi `mac_cleaner.swift`.
- Versi program diperbarui dari `4.0.0` menjadi `4.1.0`.
- Header komentar diperbarui: tambah catatan keamanan, known limitations, dan indeks struktur file per section.

### 🔧 Perintah Build
```bash
swiftc -O -o mac_cleaner mac_cleaner.swift
```

---

## [4.0.0] — 2025-07-01

### ✨ Ditambahkan
- **Port lengkap ke Swift** dari versi Go sebelumnya (`mac_cleaner_v4.go`) — tidak ada dependensi eksternal, hanya Swift stdlib + Foundation.
- **Rules Engine berbasis YAML** (`~/.mac-cleaner-rules.yaml`) — pengguna bisa mendefinisikan aturan kustom berdasarkan `path_contains`, `min_age_days`, `min_size_mb`, dan `extensions`.
- **Deteksi cache iCloud** (`--icloud`) — memindai direktori CloudStorage, bird daemon cache, placeholder `.icloud`, dan iCloud Trash, lalu menampilkan laporan per kategori tanpa menghapus file.
- **Parallel scan** menggunakan `DispatchQueue` + `DispatchSemaphore` (concurrency 6).
- **Progress bar** real-time saat scanning berlangsung.
- **Top-20 cache offenders** (`--top`) — menampilkan direktori cache terbesar secara terurut.
- **LaunchAgent scheduler** (`--install-agent` / `--remove-agent`) — auto-clean mingguan.
- **Mode interaktif** (tanpa flag) dengan landing page berbasis menu TUI.
- **Output JSON** (`--json`) untuk integrasi pipeline otomasi.
- **Flag `--min-age N`** untuk menyaring file berdasarkan usia minimum (hari).
- **Mode `--auto`** untuk eksekusi non-interaktif oleh LaunchAgent.
- **Template rules default** via `--init-rules`: Xcode DerivedData, Homebrew, npm, pip, Gradle.

### 🔒 Keamanan & Perlindungan
- Pemeriksaan berlapis sebelum penghapusan: path sistem dilindungi, symlink dilewati, file milik UID lain dilewati, file yang sedang dibuka (via `lsof`) dilewati, file bertanda *immutable* dilewati.
- File dimodifikasi dalam 1 jam terakhir otomatis dilewati.
- File yang dikarantina macOS (unduhan internet) dilewati.
- **Penghapusan ke Trash** — file selalu bisa dipulihkan.

### 🏗️ Arsitektur
- Satu file sumber tunggal — kompilasi langsung dengan `swiftc`.
- Parser YAML ditulis sendiri, zero-dependency.
- Logging ke `~/mac-cleaner.log` dengan format `timestamp | action | path | size`.

---

## [3.x] — (Go Implementation)

Versi sebelumnya diimplementasikan dalam bahasa Go (`mac_cleaner_v4.go`).
Versi Swift ini adalah port penuh dengan fitur yang setara beserta tambahan di atas.

---

> **Catatan:** File ini diperbarui secara manual. Untuk melihat riwayat commit lengkap, gunakan `git log`.
