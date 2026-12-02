# EXD Power Bar (SketchUp 2022 – 2027)

Plugin SketchUp modular terpadu dengan satu toolbar dan panel kontrol modern (`UI::HtmlDialog`):

Sejak v1.3.0 panel memakai bahasa Inggris dan tab Round + Bevel digabung jadi satu tool **Edges** (pilihan *Corner* = Round, *Edges & loops* = Bevel).

1. **Round** — Melengkungkan sudut garis edge 3D/2D (`Round`, `Chamfer`, `Cove`) secara parametrik.
2. **Bevel** — Membulatkan/bevel tepi keliling, loop kurva, face, maupun seluruh sisi objek 3D dengan sudut 3-arah.
3. **Push Pull (JPP)** — *Joint Push Pull* untuk menebalkan atau mendorong banyak `face` maupun permukaan lengkung (`Joint`, `Vector`, `Normal`, `Follow`).
4. **Vector 3D** — Konversi langsung file vektor `.svg`, `.pdf`, dan Adobe `.ai` menjadi objek `Solid 3D`, `Line Art 3D`, `Bidang 2D`, atau `Garis 2D`.
5. **Bend (TrueBend)** — Membengkokkan objek `Group` atau `Component` secara halus (`-360°` s/d `+360°`, sumbu `X→Y`, `X→Z`, `Y→X`, `Y→Z`) dengan *live preview* dan edit modular.
6. **Auto-Update** — Cek versi terbaru & install `.rbz` 1-klik langsung dari GitHub Releases / `version.json` / Google Drive.

---

## Cara Install di SketchUp (2022 – 2027)

### Cara 1: File `.rbz` (Disarankan)
1. Unduh file `EXD_Power_Bar_v1.3.0.rbz` dari halaman **Releases** repository ini (atau buat sendiri lewat `python scripts/build_rbz.py`).
2. Buka SketchUp → **Extensions → Extension Manager**.
3. Klik **Install Extension…** dan pilih file `.rbz`.

### Cara 2: Copy Manual (Development)
Salin `exd_power_bar.rb` dan folder `exd_power_bar/` ke folder Plugins SketchUp:
```text
%AppData%\SketchUp\SketchUp <Versi>\SketchUp\Plugins\
```

---

## Cara Push Update ke Tim via GitHub Releases

1. Naikkan versi di `exd_power_bar.rb` (`VERSION = '1.1.0'`) dan `version.json`.
2. Jalankan `python scripts/build_rbz.py` untuk menghasilkan `dist/EXD_Power_Bar_v1.1.0.rbz`.
3. Commit & push ke GitHub, lalu buat **GitHub Release** baru dengan tag `v1.1.0` dan lampirkan file `.rbz`.
4. Di panel **EXD Power Bar** milik anggota tim, masukkan URL GitHub repo (`https://github.com/dwiki-a11y/exd-power-bar`) atau link `version.json` sekali saja — update berikutnya muncul otomatis!
