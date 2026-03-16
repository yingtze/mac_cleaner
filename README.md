# 🧹 mac_cleaner

**macOS Smart Cache Cleaner** — bersihkan sampah digital Mac kamu dengan aman, cerdas, dan tanpa drama.

> Ditulis dalam Swift murni. Tanpa dependensi eksternal. Tanpa izin aneh-aneh.

---

## Mengapa mac_cleaner?

Seiring waktu, Mac kamu menumpuk gigabyte file-file yang sudah tidak terpakai — cache aplikasi, log lama, file temp yang terlupakan, sisa build Xcode. Semua itu memenuhi disk tanpa kamu sadari.

`mac_cleaner` hadir untuk membereskan itu semua dengan **pendekatan yang hati-hati**: setiap file diperiksa berlapis-lapis sebelum dihapus, dan semua penghapusan dikirim ke Trash — bukan dihapus permanen. Kamu tetap memegang kendali penuh.

---

## Fitur Utama

| Fitur | Keterangan |
|---|---|
| 🔍 **Dry Run** | Lihat dulu apa yang akan dihapus, tanpa benar-benar menghapus |
| 🗑️ **Delete ke Trash** | Penghapusan aman — file selalu bisa dipulihkan |
| 📋 **Rules Engine** | Aturan kustom berbasis YAML sesuai kebutuhanmu |
| ☁️ **iCloud Scan** | Deteksi cache iCloud tanpa menghapus satu pun file |
| 📊 **Top 20 Cache** | Temukan direktori paling boros ruang disk |
| ⏰ **Auto-Clean** | Jadwalkan pembersihan mingguan via LaunchAgent |
| 🖥️ **Menu Interaktif** | TUI ramah pengguna untuk penggunaan sehari-hari |
| 📄 **JSON Output** | Cocok untuk pipeline otomasi dan scripting |

---

## Instalasi

### Prasyarat
- macOS 12 Monterey atau lebih baru
- Swift 5.8+ (sudah termasuk di Xcode Command Line Tools)

### Build dari Source

```bash
# Unduh source
git clone https://github.com/yingtze/mac_cleaner.git
cd mac_cleaner

# Kompilasi
swiftc -O -o mac_cleaner mac_cleaner.swift

# (Opsional) Pasang ke PATH
sudo mv mac_cleaner /usr/local/bin/
```

---

## Cara Penggunaan

### Mode Interaktif (Direkomendasikan)

Jalankan tanpa flag untuk membuka menu interaktif:

```bash
./mac_cleaner
```

Kamu akan disambut dengan menu berisi semua fitur — ideal untuk penggunaan harian.

### Mode Command-Line

```bash
# Lihat preview file yang bisa dihapus
./mac_cleaner --dry-run

# Jalankan pembersihan (pindah ke Trash)
./mac_cleaner --delete

# Tampilkan detail setiap file
./mac_cleaner --dry-run --verbose

# Output dalam format JSON
./mac_cleaner --dry-run --json

# Hanya hapus file yang sudah berumur minimal 7 hari
./mac_cleaner --delete --min-age 7

# Tampilkan 20 direktori cache terbesar
./mac_cleaner --top

# Periksa penggunaan cache iCloud
./mac_cleaner --icloud
```

### Penjadwalan Otomatis

```bash
# Pasang auto-clean mingguan via LaunchAgent
./mac_cleaner --install-agent

# Hapus jadwal
./mac_cleaner --remove-agent
```

---

## Rules Kustom

Buat file aturan kustom untuk menyesuaikan perilaku pembersihan:

```bash
# Generate template rules default
./mac_cleaner --init-rules
```

File akan dibuat di `~/.mac-cleaner-rules.yaml`. Contoh isi:

```yaml
rules:
  - name: "Xcode DerivedData"
    path_contains: "DerivedData"
    min_age_days: 14
    min_size_mb: 1

  - name: "npm cache"
    path_contains: ".npm/_cacache"
    min_age_days: 30
    min_size_mb: 1

  - name: "File video temp"
    path_contains: "Temp"
    min_age_days: 3
    extensions: [".mp4", ".mov", ".avi"]
```

**Parameter yang tersedia:**

| Parameter | Tipe | Keterangan |
|---|---|---|
| `name` | string | Nama aturan (wajib) |
| `path_contains` | string | Path harus mengandung teks ini |
| `min_age_days` | int | Usia file minimum (hari) |
| `min_size_mb` | int | Ukuran file minimum (MB) |
| `extensions` | list | Daftar ekstensi file yang cocok |

---

## Sistem Keamanan

`mac_cleaner` dirancang dengan prinsip **"jangan sampai salah hapus"**. Setiap file melewati pemeriksaan berikut sebelum dihapus:

- ✅ Bukan path sistem kritis (`/System`, `/usr`, `/bin`, dst.)
- ✅ Bukan symlink
- ✅ Dimiliki oleh user yang sedang login
- ✅ Tidak bertanda *immutable*
- ✅ Tidak sedang dibuka oleh proses lain (via `lsof`)
- ✅ Tidak dimodifikasi dalam 1 jam terakhir
- ✅ Tidak dikarantina macOS (unduhan internet)
- ✅ Direktori induk tidak mengandung lock file
- ✅ **Semua penghapusan ke Trash** — bukan permanent delete

---

## Log Aktivitas

Setiap aktivitas dicatat di `~/mac-cleaner.log` dengan format:

```
03/01/25, 14:32:01 | DELETE | /Users/john/Library/Caches/com.app/cache.db | 4096 bytes
```

---

## Daftar Perintah Lengkap

```
mac_cleaner v4.1.0 -- macOS Smart Cache Cleaner

Usage: mac_cleaner [options]

  (no flags)        Buka menu interaktif
  --dry-run         Preview file yang bisa dihapus
  --delete          Pindahkan file ke Trash
  --verbose         Tampilkan setiap file secara detail
  --json            Output dalam format JSON
  --top             Tampilkan Top-20 direktori cache terbesar
  --icloud          Laporan penggunaan cache iCloud
  --install-agent   Pasang auto-clean mingguan (LaunchAgent)
  --remove-agent    Hapus LaunchAgent
  --init-rules      Buat file rules default
  --auto            Mode non-interaktif (digunakan oleh LaunchAgent)
  --min-age N       Filter file berdasarkan usia minimum (hari)
  --help            Tampilkan bantuan ini
```

---

## Kontribusi

Pull request dan laporan bug sangat disambut! Pastikan kamu:

1. Fork repository ini
2. Buat branch fitur: `git checkout -b fitur/nama-fitur`
3. Commit perubahan: `git commit -m "Tambah fitur: nama fitur"`
4. Push ke branch: `git push origin fitur/nama-fitur`
5. Buka Pull Request

---

## Lisensi

Didistribusikan di bawah lisensi MIT. Lihat file `LICENSE` untuk detail lengkap.

---

<p align="center">Dibuat dengan ❤️ untuk pengguna Mac yang peduli ruang disk</p>
