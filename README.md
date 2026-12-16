# Cockpit
Pemantau sistem di menu bar macOS (pengganti Activity Monitor/Stats). Satu file Swift, tanpa dependensi, tanpa akses jaringan.

Menu bar (satu baris): CPU, GPU, RAM, Disk R/W, Network ↓/↑ (pilih lewat "Show in Menu Bar"). Dropdown = satu panel custom (Dashboard): grafik CPU (System merah / User biru), GPU % dan memori GPU (IOAccelerator), rincian memori (App/Wired/Compressed/Swap/Pressure), network & disk per detik, sisa disk, top 5 proses CPU & memori berdampingan (dari `ps`). Klik baris mana pun untuk membuka Activity Monitor.

Build & pasang: `./build.sh` → `/Applications/Cockpit.app` (ad-hoc signed). Launch at Login lewat menu aplikasi.
