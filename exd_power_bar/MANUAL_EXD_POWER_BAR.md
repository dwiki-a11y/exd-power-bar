# Manual Penggunaan — EXD Power Bar (SketchUp)

Panduan ringkas dan praktis untuk tim menggunakan **EXD Power Bar** di SketchUp 2022–2027. Plugin ini menggabungkan 5 tool modular dalam satu toolbar dan satu jendela kontrol: **Round**, **Bevel**, **Push Pull (JPP)**, **Vector 3D (SVG/PDF/AI)**, dan **Bend (TrueBend)** — dilengkapi sistem **Auto-Update** via GitHub atau Google Drive.

---

## 1. Instalasi & Membuka Plugin

### A. Instalasi Mudah (Untuk Tim)
1. **Extract** file `EXD_Power_Bar_v1.0.0.zip`.
2. Buka SketchUp (**2022 – 2027**), masuk ke **Extensions → Extension Manager**.
3. Klik **Install Extension…**, lalu pilih `EXD_Power_Bar_v1.0.0.rbz`.
4. *(Alternatif Copy Manual)* Salin isi folder `Manual_Copy_Plugins\` (`exd_power_bar.rb` + folder `exd_power_bar\`) ke `%AppData%\SketchUp\SketchUp <Versi>\SketchUp\Plugins\` lalu **Restart SketchUp**.

> [!TIP]
> Jika ingin memuat ulang plugin di SketchUp tanpa restart (misalnya setelah update file), buka **Extensions → Developer → Ruby Console**, lalu jalankan:
> ```ruby
> EXDPowerBar.reload
> ```

### B. Mengenal Toolbar & Menu
Plugin dapat dibuka melalui menu **Plugins → EXD Power Bar** atau langsung dari toolbar **EXD Power Bar** yang memiliki 6 tombol:

| Tombol Toolbar | Fungsi |
| :--- | :--- |
| **EXD Power Bar** | Membuka panel utama (otomatis mendeteksi objek yang sedang diseleksi, atau membuka tab terakhir) |
| **EXD Round** | Langsung membuka tab **Round** (melengkungkan sudut garis edge) |
| **EXD Bevel** | Langsung membuka tab **Bevel** (membulatkan/bevel tepi, loop kurva, dan sudut 3D) |
| **EXD Joint Push Pull** | Langsung membuka tab **Push Pull** (mendorong/menebalkan permukaan datar & lengkung) |
| **EXD Vector 3D** | Langsung membuka tab **Vector 3D** (mengubah file `.svg`, `.pdf`, `.ai` menjadi objek 3D) |
| **EXD Bend** | Langsung membuka tab **Bend** (membengkokkan Group/Component secara halus seperti TrueBend) |

> [!IMPORTANT]
> **Aturan Wajib Group / Component:** Jika garis atau bidang yang ingin diedit berada di dalam **Group** atau **Component**, lakukan **double-click** untuk masuk ke dalam Group/Component tersebut terlebih dahulu sebelum mengklik edge/face.

---

## 2. Alur Dasar & Fitur Modular (Berlaku di Semua Tab)

Semua hasil dari **EXD Power Bar** bersifat **modular (parametrik)**:
1. **Live Preview 3D**: Saat menggeser slider atau mengganti angka, garis pratinjau biru tampil langsung di viewport sebelum model diubah.
2. **Mode Edit Modular**: Setelah menekan **Terapkan**, panel tidak langsung tertutup dan otomatis masuk ke **Mode Edit Modular** — nilai masih bisa diubah-ubah langsung.
3. **Edit Ulang Kapan Saja**: Jika panel sudah ditutup, buka lagi **EXD Power Bar**, lalu **klik hasil Round / Bevel / JPP / Vector 3D** yang pernah dibuat. Panel otomatis memuat nilai lamanya untuk diedit atau dikembalikan (**Reset Tajam** / **Reset** / **Hapus**).
4. **Auto-update**: Centang **Auto-update model saat nilai diubah (Mode Edit)** agar model 3D langsung berubah otomatis setiap kali Anda melepas slider, memilih preset, atau menekan `Enter`.

---

## 3. Panduan Tiap Tab

### Tab 1: `Round` — Melengkungkan Sudut Garis Edge
Cocok untuk membuat sudut meja, papan, tiang, atau sudut bidang 2D menjadi melengkung/chamfer/cekung.

**Langkah Pakai:**
1. Klik tombol **EXD Round** (atau pilih tab **Round**).
2. Klik **1 garis edge sudut** (pertemuan 2 bidang) langsung di viewport — atau seleksi edge dulu sebelum membuka plugin.
   - Tahan **`Shift + Klik`** untuk memilih beberapa sudut sekaligus.
3. Pilih **Tipe Lengkungan**:
   - **Round**: Lengkungan bulat halus (*fillet*).
   - **Chamfer**: Potongan miring datar (1 segmen).
   - **Cove**: Lengkungan cekung ke dalam.
4. Atur **Radius** (pakai slider, ketik angka, pilih satuan `mm`/`cm`/`m`/`inch`, atau klik preset `10%`, `25%`, `50%`, `75%` dari batas maksimum) dan **Segmen** (`2–64`).
5. Klik **Terapkan Round** (atau tekan **`Enter`**).

---

### Tab 2: `Bevel` — Membulatkan Tepi, Loop Kurva, & Sudut 3D
Cocok untuk membulatkan atau mem-bevel tepi keliling papan, bukaan frame/jendela yang memiliki garis lurus + lengkung, atau seluruh sisi kotak 3D.

**Langkah Pakai:**
1. Klik tombol **EXD Bevel** (atau tab **Bevel**).
2. Pilih **Mode Pilih Klik**:
   - **Auto Loop / Kurva** *(disarankan)*: 1 klik pada satu garis tepi otomatis mengambil seluruh rangkaian loop/kurva yang terhubung.
   - **Per Edge**: Memilih garis satu per satu (`Double-klik` tetap mengambil loop penuh).
   - Anda juga bisa langsung mengklik sebuah **Face** untuk memilih seluruh batas tepinya, atau seleksi edge terlebih dahulu lalu buka plugin.
   - Tahan **`Shift + Klik`** untuk menambah atau mengurangi edge dari pilihan.
3. Pilih **Profil Tepi** (`Round`, `Bevel`, atau `Cove`), atur **Offset / Radius** dan **Segmen** (`2–32`).
4. Klik **Terapkan Bevel** (atau tekan **`Enter`**).

---

### Tab 3: `Push Pull` — Joint Push Pull (Datar & Lengkung)
Cocok untuk menebalkan atau mendorong banyak `face` sekaligus maupun permukaan lengkung (silinder, atap lengkung, backdrop melengkung) tanpa membuat sambungan antar bidang pecah.

**Langkah Pakai:**
1. Klik tombol **EXD Joint Push Pull** (atau tab **Push Pull**).
2. Klik **Face** atau permukaan lengkung di viewport:
   - Jika **Pilih 1 permukaan lengkung otomatis** dicentang, 1 klik pada bidang lengkung otomatis memilih seluruh permukaan halusnya (*soft/smooth*).
   - Tahan **`Shift + Klik`** untuk menambah/mengurangi face lain.
3. Pilih **Mode Push Pull**:
   - **Joint**: Menggeser permukaan lengkung secara menyatu dengan ketebalan seragam.
   - **Vector**: Mendorong semua face ke 1 arah sumbu tetap (`Auto`, `Biru (Z)`, `Merah (X)`, `Hijau (Y)`).
   - **Normal**: Mendorong tiap face tegak lurus terhadap normalnya masing-masing.
   - **Follow**: Mendorong mengikuti arah normal rata-rata seluruh seleksi.
4. Atur **Jarak / Ketebalan** (bisa **negatif `-`** untuk mendorong ke arah berlawanan).
5. Atur **Finishing & Dinding Tepi**:
   - **Thickening (Solid)**: Mempertahankan bidang asli dan menutup sisi belakang sehingga langsung menjadi objek solid berketebalan.
   - **Push-Pull (Geser)**: Menggeser/menghapus bidang asli ke posisi baru.
   - **Dinding Tepi**: `Keliling` (dinding di tepi luar saja), `Per Face` (dinding di tiap face), atau `Tanpa Dinding`.
   - Centang **Buat hasil sebagai Group baru** jika ingin hasil terpisah sebagai Group.
6. Klik **Terapkan JPP** (atau tekan **`Enter`**).

---

### Tab 4: `Vector 3D` — Konversi SVG, PDF, & Adobe AI ke 3D
Cocok untuk mengubah logo, huruf potong (*signage*), ornamen CNC/laser, atau garis *line art* dari file **`.svg`**, **`.pdf`**, maupun **`.ai`** langsung menjadi objek 3D di SketchUp.

**Langkah Pakai:**
1. Klik tombol **EXD Vector 3D** (atau tab **Vector 3D**).
2. Klik **Pilih File Vektor (SVG / PDF / AI)** dan pilih file Anda.
   - Jika file PDF memiliki lebih dari 1 halaman, atur nomor pada **Halaman PDF**.
3. Pilih **Mode Hasil 3D**:
   - **Solid 3D**: Otomatis mendeteksi bentuk luar & lubang dalam (seperti lubang huruf `O`, `A`, `B`) lalu melakukan *Extrude* menjadi 3D solid halus.
   - **Line Art 3D**: Mengubah garis tipis / *line art* terbuka menjadi pita 3D berketebalan (atur **Lebar Garis** dan **Tinggi Extrude**).
   - **Bidang 2D**: Menghasilkan face 2D datar saja (lubang sudah terpotong).
   - **Garis 2D**: Mengimpor garis vektor 2D bersih di dalam Group.
4. Atur **Lebar Target** (atau klik **Ukuran Asli** untuk memakai skala file asli), **Tinggi / Tebal 3D (Extrude)**, dan **Kehalusan Kurva Bezier** (`3–24`).
5. *(Opsional)* Klik pada bidang model di viewport untuk menentukan titik penempatan objek.
6. Klik **Buat 3D Object**.

---

### Tab 5: `Bend` — Membengkokkan Objek 3D (TrueBend Style)
Cocok untuk membengkokkan papan, profil, tulisan 3D, kisi-kisi, atau model apapun yang sudah dijadikan **Group** atau **Component** secara mulus tanpa merusak objek asli.

**Langkah Pakai:**
1. Pastikan objek sudah berupa **Group** atau **Component**.
2. Klik tombol **EXD Bend** (atau tab **Bend**), lalu klik objek Group/Component di viewport (atau seleksi dulu sebelum membuka tool).
3. Pilih **Arah Lengkungan (Sumbu)**:
   - **`X → Y`**: Melengkungkan panjang arah X (merah) membelok ke sumbu Y (hijau).
   - **`X → Z`**: Melengkungkan panjang arah X (merah) naik/turun ke sumbu Z (biru).
   - **`Y → X`**: Melengkungkan panjang arah Y (hijau) membelok ke sumbu X (merah).
   - **`Y → Z`**: Melengkungkan panjang arah Y (hijau) naik/turun ke sumbu Z (biru).
4. Atur **Sudut Lengkungan** (`-360°` s/d `+360°`, bisa klik preset cepat atau ketik angka di VCB lalu `Enter`) dan **Segmen** (`2–48` irisan halus).
5. Klik **Terapkan Bend** (atau tekan **`Enter`**). Hasil tetap **modular** — klik lagi objek untuk ubah sudut atau tekan **Reset Lurus** untuk mengembalikan ke bentuk lurus semula.

---

## 4. Auto-Update Otomatis (GitHub / Google Drive)

Tim tidak perlu mengunduh ZIP baru secara manual setiap kali ada pembaruan:
1. Klik tombol versi (`v1.0.0`) di pojok kanan atas panel **EXD Power Bar**.
2. Tempel link sumber update dari admin tim:
   - **GitHub Releases API** (`https://api.github.com/repos/USER/REPO/releases/latest` — atau cukup link repo GitHub `https://github.com/USER/REPO`),
   - **GitHub Raw `version.json`** (`https://raw.githubusercontent.com/USER/REPO/main/version.json`), atau
   - **Google Drive Share Link** ke file `version.json` publik.
3. Klik **Simpan**. Selanjutnya setiap panel dibuka, EXD Power Bar otomatis mengecek versi terbaru dan menampilkan banner **Update** 1-klik.

---

## 5. Ringkasan Shortcut Keyboard & Mouse

| Aksi | Fungsi |
| :--- | :--- |
| **`Shift + Klik`** | Tambah / kurangi target (Round, Bevel, JPP) |
| **`Double-klik`** | Ambil seluruh Loop (Bevel) atau seluruh permukaan lengkung (JPP) |
| **`Enter`** | Terapkan / Update nilai yang sedang aktif |
| **`Esc`** | Hapus pilihan target aktif; tekan `Esc` sekali lagi untuk keluar dari tool |
| **Ketik angka + `Enter`** *(VCB)* | Input cepat ukuran di Measurements Box (mis. `15mm`, `-20mm`, `2.5cm`, atau `12s` untuk jumlah segmen) |

---

## 6. Solusi Masalah Umum (Troubleshooting)

- **Tidak bisa mengklik garis/bidang pada objek**: Pastikan Group/Component sudah dibuka (**double-click** masuk ke dalamnya).
- **Radius ditolak / terlalu besar**: Kurangi nilai **Radius** di bawah batas **Maks** yang ditampilkan di panel (batas otomatis dihitung dari panjang sisi terdekat).
- **File PDF atau AI terbaca kosong ("Tidak ada garis/vektor ditemukan")**: Pastikan file PDF/AI berisi objek **vektor/kurva** (bukan gambar foto/PNG/JPG yang di-paste ke dalam PDF/AI). Di Adobe Illustrator, pastikan opsi *Create PDF Compatible File* aktif saat menyimpan `.ai`, atau export ke `.svg`.
- **Hasil terlihat tidak sesuai**: Gunakan tombol **Reset Tajam / Reset** di panel atau tekan **`Ctrl + Z`** di SketchUp untuk mengembalikan ke kondisi semula dalam satu langkah.
