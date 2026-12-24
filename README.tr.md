# Ro-Installer

[English](README.md) · **Türkçe**

![Ro-Installer simgesi](assets/branding/roasd-app-icon.png)

Ro-Installer, Fedora KDE tabanlı Linux dağıtımı Ro-ASD'nin sistem yükleyicisidir.
Ro-ASD canlı oturumunda çalışır, hazırlanmış sistemi seçtiğin diske kopyalar, açılabilir
hâle getirir ve sonucu denetler. Canlı oturumda adı "Ro-ASD'yi Kur" olarak görünür.

ISO üretmez, çekirdek seçmez, kullanıcı hesabı oluşturmaz. Bunlar Ro-ASD'nin başka
parçalarının işidir.

**İçindekiler:**
[Durum](#durum) ·
[Kurulum yolları](#kurulum-yolları) ·
[Kurmadan önce](#kurmadan-önce) ·
[Mimari](#mimari) ·
[Güvenlik önlemleri](#güvenlik-önlemleri) ·
[Bilinen sınırlar](#bilinen-sınırlar-ve-açık-işler) ·
[Katkı](#katkı) ·
[Test](#test) ·
[Derleme ve yayın](#derleme-ve-yayın) ·
[Depo haritası](#depo-haritası)

## Durum

| Konu | Durum |
|---|---|
| Burada anlatılan sürüm | 3.2.0. Güncel sürüm için [yayınlara](https://github.com/Project-Ro-ASD/ro-Installer/releases) bak |
| Çalışan | Tüm disk, boş alan, bölümün yerine kurma, bölüm küçültme |
| Henüz yok | Elle bölümleme (listede görünür, seçilemez), disk şifreleme |
| Sanal makinede denenen | 3.0.0, elle bölümleme dışındaki 25 sınavın 25'ini geçti. Gerçek Windows 11'in yanına, Secure Boot açık ve kapalı kurulum da bunların içinde. Linux yanına kurulumda **taklit** bir Ubuntu bölümü kullanıldı |
| 3.2.0 için denenen | Temiz kurulum ve kurulu Ro-ASD'nin yerine kurulum. 3.0.0'daki sınavların tamamı tekrarlanmadı |
| **Düzenli olarak denenmeyen** | **Fiziksel bilgisayarlar**; NVMe diskler, üretici UEFI yazılımları ve harici USB diskler dahil |

Bu program bölüm siler ve küçültür. Kullanmadan önce, kaybetmeyi göze alamayacağın her
şeyi yedekle.

## Kurulum yolları

| Yol | Ne olur | Ne korunur |
|---|---|---|
| Tüm disk | Seçilen disk silinir ve yeniden bölümlenir | Diğer diskler |
| Boş alan | Ayrılmamış tek bir alanın içinde üç yeni bölüm oluşturulur | Mevcut bölümlerin hepsi |
| Bölümün yerine kur | Seçip onayladığın tek bölüm silinir, yeri kullanılır | Diğer bölümlerin hepsi; varsa mevcut EFI bölümü yeniden kullanılır |
| Küçült | NTFS (genelde Windows `C:`), ext4 ya da tek diskli Btrfs bölümü küçültülür, Ro-ASD sonunda açılan yere kurulur | Küçültülen bölümdeki dosyalar ve diğer bölümlerin hepsi |

Her yol aynı düzeni kurar:

| Bölüm | Dosya sistemi | Boyut | Bağlandığı yer |
|---|---|---|---|
| EFI | FAT32 | 512 MiB. Yerine kurma ve küçültme, diskteki mevcut bölümü kullanır | `/boot/efi` |
| Boot | ext4 | 2 GiB | `/boot` |
| Kök | Btrfs, etiketi `Ro-ASD` | kalan alan, en az 40 GiB | `/`, `/home`, `/var/log`, `/var/cache`, `/var/tmp` alt birimleri |

Takas (swap) bölümü oluşturulmaz; kurulu sistem ZRAM kullanır. EFI bölümlerinde bulunan
Windows ve Linux sistemleri açılış menüsüne eklenir.

Arayüz 12 dildedir; sağdan sola yazılan Arapça ve Farsça da bunların içindedir.

## Kurmadan önce

**Gerekenler:** UEFI kipinde açılan x86_64 bir bilgisayar ve yaklaşık 43 GiB alan. Tüm
disk dışındaki yollar GPT bölüm tablosu da ister. Canlı imaj Ro-ASD 44 olmalıdır;
yükleyici bunu denetler.

**Windows'un yanına kuracaksan:**

1. Dosyalarını yedekle.
2. BitLocker'ı ya da "Cihaz şifrelemesi"ni kapat, şifre çözme bitene kadar bekle. Önce
   kurtarma anahtarını başka bir yere kaydet.
3. Hızlı Başlatma'yı kapat.
4. Windows'u tamamen kapat; uyku ya da hazırda bekletme kullanma.

2, 3 ve 4. adımlar eksikse yükleyici bölümü küçültmeyi reddeder ve nedenini yazar.
Küçültmeden sonra Windows ilk açılışta diski bir kez denetleyebilir.

**Disk reddedilirse:** Yükleyici, canlı sistemin çalıştığı diski, kullanımdaki diskleri,
salt okunur diskleri ve çekirdeğin "çıkarılabilir" saydığı diskleri kabul etmez.
Sonuncusunu şu komutla görebilirsin; `RM` sütunu `0` olmalı:

```bash
lsblk -d -o NAME,SIZE,MODEL,TRAN,RM
```

**Kurulum başarısız olursa:** Ekran nedenini ve diske dokunulup dokunulmadığını yazar.
Yeniden başlatmadan önce günlüğü o ekrandan dışa aktar ve bir USB belleğe kopyala; canlı
oturuma kaydedilen dosyalar yeniden başlatınca silinir.

## Mimari

### Temel fikir

Gördüğün pencerenin diske yazma yetkisi yoktur; yalnızca kullanıcının ne istediğini
anlatabilir. Root olarak çalışan küçük bir program diski **yeniden** okur, planı
**kendisi** hesaplar ve kurulumu ancak iki plan birebir aynıysa başlatır.

```mermaid
flowchart TD
    UI["Arayüz (Flutter)<br/>normal kullanıcı"]
    PK["polkit<br/>yetki sorar"]
    H["ro-installer-helper (Python)<br/>root: isteği, diski ve planı denetler"]
    W["Salt okunur işçiler (Python)<br/>GPT, dosya sistemleri, diğer sistemler"]
    S["ro-installer-session (Python)<br/>root: özel bağlamalar, kilit, alt süreçler"]
    B["ro-installer-backend (derlenmiş Dart)<br/>root: dokuz aşama"]
    T["Sistem araçları<br/>sfdisk, mkfs, rsync, dracut, grub2"]

    UI -->|"tek JSON isteği"| PK --> H
    H --> W
    H -->|"onaylanan plan"| S --> B
    B -->|"komut istekleri"| S
    S --> T
    H -->|"ilerleme ve sonuç"| UI
```

### Parçalar ve görevleri

| Parça | Yetkisi | Görevi | Kaynak |
|---|---|---|---|
| Arayüz | kullanıcı | Sorular, özet, onay, ilerleme, günlüğü dışa aktarma | [`lib/ui`](lib/ui), [`lib/state`](lib/state) |
| Yardımcı istemcisi | kullanıcı | Yardımcıyı `pkexec` ile başlatır, her yanıtı denetler | [`lib/services/helper_client.dart`](lib/services/helper_client.dart) |
| Yardımcı (helper) | root | Güvenlik sınırı: isteği doğrular, diski tanır, planı yeniden hesaplar, kilidi tutar | [`linux/ro-installer-helper`](linux/ro-installer-helper) |
| GPT işçisi | root, salt okunur | Bölüm tablosunun iki kopyasını okur, düzeni ve parmak izini hesaplar | [`linux/ro_installer_gpt.py`](linux/ro_installer_gpt.py) |
| Bölüm işçisi | root, salt okunur | Hangi bölümün değiştirilebileceğini, küçültülebileceğini ya da kullanılabileceğini ve nedenini belirler | [`linux/ro_installer_manual.py`](linux/ro_installer_manual.py) |
| Sistem işçisi | root, salt okunur | EFI bölümlerindeki Windows ve Linux'u bulur | [`linux/ro_installer_systems.py`](linux/ro_installer_systems.py) |
| Küçültme motorları | root | NTFS, ext4 ve Btrfs'i denetler, boyutlandırır | [`linux/ro_installer_ntfs.py`](linux/ro_installer_ntfs.py), [`linux/ro_installer_linuxfs.py`](linux/ro_installer_linuxfs.py) |
| Oturum (session) | root | Bağlamaları yalıtır, uyku ve kapanmayı engeller, bütün komutları çalıştırır | [`linux/ro-installer-session`](linux/ro-installer-session) |
| Motor | root | Dokuz aşamayı yürütür | [`lib/services/install_service.dart`](lib/services/install_service.dart), [`lib/services/install_stages`](lib/services/install_stages) |
| Kayıtlar | root | Komut satırı ve gizli bilgi içermeyen yapılandırılmış günlük | [`linux/ro_installer_records.py`](linux/ro_installer_records.py) |

Plan modelleri hem Dart'ta hem Python'da vardır. Bu bilinçlidir: iki taraf ayrı ayrı
hesaplar, testler ikisini karşılaştırır.

### Kurulum sırasında ne olur?

1. Kullanıcı bir disk seçer. Yardımcı diski denetler ve kimliğini döndürür: yol, aygıt
   numarası, boyut ve çekirdeğin disk sıra numarası.
2. Kullanıcı kurulum yolunu seçer. Yardımcı bölüm tablosunu okur ve olası seçenekleri
   listeler; reddettiği her bölümün nedenini yazar.
3. Özet ekranı neyin silineceğini, neyin kalacağını ve hangi sistemlerin bulunduğunu
   gösterir. Kullanıcı onaylar.
4. Arayüz tam olarak bu planı gönderir. Yardımcı kilidi alır, diski yeniden okur ve
   karşılaştırır.
5. Oturum motoru başlatır. 1. aşamadan önce salt okunur bir denetim araçları, canlı
   sistemin sürümünü, gerekli dosyaları ve gerçekten gereken alanı doğrular.
6. Motor ilk yazmadan hemen önce durur ve izin ister (`ready`). Yardımcı diski ve planı
   **bir kez daha** denetler, sonra `continue` yanıtını verir. Bir şey değiştiyse hiçbir
   şey yazılmaz.
7. Dokuz aşama çalışır. Arayüz başarıyı ancak yardımcı onaylayınca bildirir; %100'e
   ulaşmak yetmez.

### Dokuz aşama

| # | Aşama | Ne yapar |
|---|---|---|
| 1 | Disk hazırlığı | Kullanımdaki hedefi reddeder |
| 2 | Bölümleme | Planda varsa küçültür, sonra bölüm tablosunu yazar ve doğrular |
| 3 | Biçimlendirme | FAT32, ext4 ve Btrfs'i yalnız doğrulanmış bölümlerde oluşturur |
| 4 | Bağlama | Alt birimleri oluşturur, hedefi `/mnt` altına bağlar |
| 5 | Kopyalama | Çalışan canlı sistemi `rsync` ile kopyalar; başka bağlamaları ve canlı oturum verisini dışarıda bırakır |
| 6 | Son hazırlık | Canlı oturum kalıntılarını ve yükleyiciyi kaldırır, root parolasını kilitler, `fstab` yazar |
| 7 | Önyükleyici | initramfs'i, açılış girdilerini, GRUB menüsünü ve "Ro-ASD" UEFI girdisini oluşturur |
| 8 | Doğrulama | Kurulan sistemi geri okur; yanlış bir şey varsa kurulumu başarısız sayar |
| 9 | Temizlik | SELinux etiketlerini yazar, bağladığı her şeyi ayırır |

Kullanıcı hesabı, bilgisayar adı, saat dilimi ve klavye burada değil, ilk açılışta
Ro-ASD'nin kendi kurulum sihirbazında ayarlanır.

Protokol alanları, sınırlar ve plan biçimleri
[mühendislik başvurusunda](docs/engineering-reference.md) (İngilizce) anlatılır.

## Güvenlik önlemleri

| Risk | Önlem | Yeri |
|---|---|---|
| Yanlış diske yazmak | Diskin tam kimliği seçimde, başlangıçta ve ilk yazmadan hemen önce yeniden denetlenir | Yardımcıda `validate_device` |
| Kullanımdaki diski silmek | Her bağlama, takas alanı, loop aygıtı ve overlay, bulunduğu diske kadar izlenir; biri çözülemezse kurulum reddedilir | Yardımcıda `Topology` |
| Onaydan sonra diskin değişmesi | Bölüm koruyan bütün yollarda plan, bölüm tablosunun SHA-256 parmak izine bağlıdır. Tüm disk yolunda diskin kimliğine bağlıdır | GPT işçisi |
| Başka bir bölüme zarar vermek | Plan dışındaki her tablo girdisinin parmak izi alınır ve aynı kalmak zorundadır | GPT işçisi, 2. aşama |
| Arayüzün ele geçirilmesi | Arayüz komut, yol, araç seçeneği ya da ortam değişkeni gönderemez; bilinmeyen alan reddedilir | Yardımcıda `parse_request` |
| İstenmeyen root erişimi | Tek program için tek polkit eylemi; yönetici yetkisi ister; `sudo` kuralı yoktur ve normal kullanımda root olarak çalışan grafik program yoktur | [`linux/org.roasd.installer.helper.policy`](linux/org.roasd.installer.helper.policy) |
| Aynı anda iki kurulum | Son alt süreç bitene kadar tutulan tek çekirdek kilidi | `InstallerLock`, oturum |
| Windows ya da Linux dosya sistemini bozmak | Yalnız temiz bölümler küçültülür. `--force` ve otomatik onarım yoktur. Yeni tablo, küçülen dosya sistemi doğrulandıktan sonra yazılır | Küçültme motorları |
| Boyutlandırmayı yarıda kesmek | Süren boyutlandırma ya da tablo yazımı zaman aşımına uğratılmaz ve öldürülmez | Oturum |
| Kurulum sırasında uyku ya da kapanma | `logind` engeli tutulur; alınamazsa kurulum başlamaz | Oturum |
| Canlı oturumun bağlamalarına dokunmak | Kurulum özel bir bağlama ad alanında çalışır ve yalnız kendi bağladıklarını ayırır; zorla ya da ertelenmiş ayırma yoktur | Oturum, [`lib/services/mount_session.dart`](lib/services/mount_session.dart) |
| Eksik kopya | `rsync` sonunda hata verirse kurulum başarısız sayılır | 5. aşama |
| Başka sistemin açılmaz olması | EFI klasörü ancak yerine kurulan sisteme ait olduğu kanıtlanırsa silinir. `EFI/Microsoft` ve `EFI/Boot` hiç silinmez | Yardımcı, `leftover_cleanup.dart` |
| Canlı oturum ayarlarının kurulu sisteme geçmesi | Root kilitlenir, canlı servis ve paketler kaldırılır; kritik noktalar yeniden denetlenir | 6. ve 8. aşama |
| Günlükte kişisel veri | Kayıtlarda sabit kodlar ve sayılar bulunur. Gösterilen hata satırları maskelenir. Hiçbir yere veri gönderilmez | Kayıtlar, yardımcı |

Ortak kural: **şüphe varsa reddet.** İlk yazmadan önceki ret, diski olduğu gibi bırakır.

### Bu önlemler neyi yapamaz?

- Yazma başladıktan sonra kurulum iptal edilemez ve geri alınamaz.
- Elektrik kesintisine, bozuk donanıma ya da root yetkili başka bir kötü niyetli sürece
  karşı korumaz.
- Maskeleme her gizli bilgiyi tanıyamaz. Günlüğü paylaşmadan önce oku.

## Bilinen sınırlar ve açık işler

### Bugünkü sınırlar

- **Gerçek donanım:** Düzenli bir test kaydı yok. En önemli eksik budur.
- **Mevcut Fedora ya da Ro-ASD'nin yanına:** İki sistem de `EFI/fedora` klasörünü
  kullandığı için küçültme reddedilir. Yerine kurma ancak bu klasörün silinecek sisteme
  ait olduğu kanıtlanırsa çalışır.
- **Yarıda kalan yerine kurma:** Kurulu Ro-ASD'nin yerine kurulum, eski sistem
  silindikten sonra kesilirse aynı işlemi yeniden denemek reddedilebilir. Tüm disk yolu
  yine çalışır.
- **Çıkarılabilir diskler:** Çekirdeğin çıkarılabilir saydığı disk hedef olamaz.
- **Reddedilen depolama:** LUKS, BitLocker, LVM, RAID ve birden çok diske yayılan Btrfs.
  XFS'in yerine kurulabilir ama XFS küçültülemez.
- **Platform:** Yalnız UEFI'li x86_64. BIOS/MBR ve ARM desteği yok.
- **Kök boyutu:** 40 GiB alt sınırı geçici bir güvenlik değeridir, ölçülmüş bir ihtiyaç
  değildir.
- **Birden çok EFI bölümü:** Böyle bir diskte yerine kurma ve küçültme reddedilir.

### Nerede yardım gerekiyor?

| Alan | Ne gerekiyor | Zorluk |
|---|---|---|
| Donanım raporu | Önemli veri olmayan bir bilgisayarda dene; modeli, UEFI yazılımını, disk türünü ve sonucu bildir | Kolay |
| Çeviri | Makine çevirisi olan dillerin, anadili o dil olan kişilerce gözden geçirilmesi | Kolay |
| Yetersiz disk ([101 numaralı kayıt](https://github.com/Project-Ro-ASD/ro-Installer/issues/101)) | Uyarının "Kur"dan sonra değil, disk seçilirken çıkması | Orta |
| Erişilebilirlik | Ekran okuyucu, klavye kullanımı ve karşıtlık denetimi | Orta |
| CI'da sanal makine testi | QEMU senaryoları bugün elle çalıştırılıyor | Orta |
| En küçük kök boyutu | Daha düşük bir değeri destekleyen ölçümler | Orta |
| Kesintiden sonra yeniden deneme | Yarım kalan yerine kurmayı güvenle tanımak | Zor |
| Elle bölümleme | v2'yi açmadan önce testlerini tamamlamak | Zor |
| Şifreleme (LUKS) | Kod bir derleme seçeneğinin arkasında; test edilmesi gerekiyor | Zor |

Zor bir işe başlamadan önce kayıt (issue) aç ve yöntemi birlikte kararlaştıralım.

## Katkı

Kayıtları ve pull request'leri Türkçe ya da İngilizce yazabilirsin.

### Ortamı hazırlama

Geliştirme Fedora'da yapılır; başvuru sürümü Fedora 44'tür. CI, Flutter 3.47.6
kullanır.

```bash
sudo dnf install git clang cmake ninja-build gtk3-devel python3 ripgrep rsync acl dosfstools e2fsprogs btrfs-progs parted gdisk ntfsprogs ntfs-3g-libs dracut kmod dbus-daemon rsms-inter-fonts
```

```bash
git clone https://github.com/Project-Ro-ASD/ro-Installer.git
```

```bash
cd ro-Installer && flutter pub get
```

Arayüzü `flutter run -d linux` ile açabilirsin. Disk denetimi ve kurulum için root
yardımcısı da gerekir; onu yalnız RPM kurar. **Kurulumu kendi bilgisayarında deneme;
sanal makine kullan.**

### İş akışı

1. Küçük bir düzeltmeden büyük her iş için önce kayıt (issue) aç.
2. Depoyu çatalla (fork) ve `main`den bir dal oluştur.
3. Değişikliği tek konuda tut; değişiklik olmadan başarısız olan bir test ekle.
4. Aşağıdaki denetimleri çalıştır.
5. Pull request aç ve şunları yaz:
   - kullanıcı neyi fark edecek,
   - disk ya da açılış için risk ne,
   - neyi denedin ve **neyi denemedin**.

### Hangi değişiklikte hangi test?

| Değiştirdiğin yer | En az çalıştırılacak |
|---|---|
| Arayüz | `flutter analyze`, `flutter test test/ui` |
| Metinler | `flutter test test/l10n`, `dart run tool/i18n_audit.dart` |
| Bir aşama | `flutter test test/services` ve sanal makinede kurulum |
| Yardımcı ya da işçi | İlgili `test/scripts/*_test.py` ve sanal makinede kurulum |
| Bölümleme, küçültme ya da açılış | Yukarıdakilerin hepsi ve o yolun sanal makine senaryoları |
| Paketleme | `scripts/01-build-rpm.sh` |
| Her şey, pull request'ten önce | `bash scripts/check-stable.sh` |

### Diske dokunan kodun kuralları

- **Emin değilsen reddet.** Okunamayan ya da beklenmeyen bir yanıtı "herhalde sorun
  yoktur" diye yorumlama.
- **Arayüze güvenme.** Yardımcı yeniden okumalı ve yeniden hesaplamalı.
- **İki tarafı birlikte değiştir.** Dart'taki plan kuralı Python'da da olmalı, bir test
  ikisini karşılaştırmalı.
- **Argümanları liste olarak ver.** Metin birleştirerek kabuk komutu kurma, aygıtlarda
  joker karakter kullanma.
- **Önce denetle, sonra yaz.** Bütün salt okunur denetimler `ready` adımından önce gelir.
- **Test geçsin diye denetimi gevşetme.** Denetim yanlışsa nedenini pull request'te
  açıkla.
- **`--force`, otomatik onarım, zorla ayırma ya da süren boyutlandırmaya zaman sınırı
  ekleme.**
- **Günlüğe yazma:** komut çıktısı, dosya adı, parola ya da ortam değişkenlerinin tam
  değeri.
- **Testte asla gerçek disk kullanma.** Geçici dosya, sahte komut ya da QEMU kullan.

### Diğer kurallar

- Kullanıcının gördüğü her metnin [`assets/i18n`](assets/i18n) içindeki 12 dosyada
  anahtarı olmalı. Görünen metni doğrudan koda yazma.
- Hata mesajı ne olduğunu ve kullanıcının şimdi ne yapabileceğini söylemeli.
- Spec dosyasında `Requires` olarak `/usr/bin` ve `/usr/sbin` dışından dosya yolu yazma;
  kütüphanenin soname'ini kullan. Diğer dosya yolları `dnf5` ile kurulumu bozabilir.
- `flutter` komutları `pubspec.lock` dosyasını değiştirebilir. Yalnız bağımlılık
  değiştirdiysen commit'e ekle.
- Yerel plan notlarını, derleme çıktılarını, günlükleri, ISO, sanal disk ve RPM
  dosyalarını commit'e ekleme.
- Yalnız [`scripts/check-source-policy.py`](scripts/check-source-policy.py) içinde
  listelenen Markdown dosyaları kabul edilir. Bu README'yi değiştirirsen
  [İngilizcesini](README.md) de değiştir.

### Sorun bildirme

Bir [kayıt](https://github.com/Project-Ro-ASD/ro-Installer/issues) aç; yükleyici
sürümünü, kurulum yolunu, bilgisayarı ve disk türünü, ne beklediğini, ne olduğunu ve
dışa aktardığın günlüğü ekle. Önce kişisel verileri çıkar.

**Güvenlik sorununda** ayrıntıyı herkese açık yazma. Yalnız "güvenlik bildirimim var"
diyen bir kayıt aç; bakımcı nasıl göndereceğini seninle kararlaştırır.

## Test

Tam yerel denetim; kabuk ve Python söz dizimini, Python testlerini, Flutter çözümleme ve
testlerini, çevirileri ve paketleme kurallarını kapsar. Hiçbiri gerçek diske yazmaz:

```bash
bash scripts/check-stable.sh
```

Sanal makine senaryoları, derlenen RPM'i canlı Ro-ASD'ye kurar, atılabilir bir disk
imajına kurulum yapar, sonucu açar ve denetler. KVM, `qemu-system-x86`, `qemu-img`,
`edk2-ovmf`, derlenmiş bir RPM ve Ro-ASD test ISO'su gerekir. ISO bu depoda bulunmaz:

```bash
scripts/test-qemu-boot-menu.sh --scenario t1 --iso /path/to/compose-test.iso
```

| Senaryolar | Kapsamı |
|---|---|
| `t1`–`t5`, `v1` | Tüm disk, boş alan, açılış menüsü, UEFI girdisi, dahili diskteki canlı imaj |
| `w1` | Gerçek Windows'un yanındaki boş alana kurulum |
| `r1`–`r6` | Bölümün yerine kurma; `r6` kurulu Ro-ASD'nin yerine kurar |
| `s1`–`s6` | NTFS küçültme; hazırda bekleyen Windows ve güç kesintisi dahil |
| `l1`–`l5` | ext4 ve Btrfs küçültme, XFS'in reddi |
| `u1`–`u17` | Elle bölümleme v2; özel test derlemesi ister |

Secure Boot ile denemek için `--secure-boot` ekle. Windows senaryoları kendi Windows disk
imajını ister. Her senaryo
[betiğin başında](scripts/test-qemu-boot-menu.sh) anlatılır; sonuçlar `outputs/vm/`
altına yazılır.

## Derleme ve yayın

RPM ve kaynak RPM'i `rpm-outputs/` içine derle:

```bash
scripts/01-build-rpm.sh
```

CI her pull request'te RPM'i Fedora 44 üzerinde derler ve denetler. Yayında sürüm;
`pubspec.yaml`, `ro-installer.spec` ve etikette aynı olmalıdır. `vX.Y.Z` etiketini
göndermek [yayın iş akışını](.github/workflows/release.yml) başlatır; iş akışı dosyaları
derler, kaynağını belgeler ve yayımlar.

**Etiketi göndermek yayımlamaktır.** Bunu yalnız bakımcılar yapar. Yayımlanan sürüm
değiştirilmez ve yeniden kullanılmaz; hata yeni sürümle düzeltilir.

## Depo haritası

| Yol | İçeriği |
|---|---|
| [`lib/ui`](lib/ui) | Ekranlar, kurulum yolu soruları ve görsel bileşenler |
| [`lib/models`](lib/models) | Planlar, disk görüntüleri ve boyut hesapları |
| [`lib/services`](lib/services) | Yardımcı istemcisi, motor, komut çalıştırıcı, günlükler |
| [`lib/services/install_stages`](lib/services/install_stages) | Dokuz aşama |
| [`bin`](bin) | Root motorunun giriş noktası |
| [`linux`](linux) | Yardımcı, işçiler, oturum, polkit kuralı ve masaüstü dosyaları |
| [`assets/i18n`](assets/i18n) | Çeviriler |
| [`scripts`](scripts) | Derleme, denetim ve sanal makine testleri |
| [`test`](test) | Dart testleri; Python testleri `test/scripts` içinde |
| [`docs`](docs) | Mühendislik başvurusu ve saklanan bir teknik rapor |

Kodu okumaya şu sırayla başlayabilirsin: önce
[`linux/ro-installer-helper`](linux/ro-installer-helper) içindeki `handle()`, sonra
[`lib/services/install_service.dart`](lib/services/install_service.dart), sonra
[`lib/ui/steps/disk_step.dart`](lib/ui/steps/disk_step.dart).

## Lisans

[MIT](LICENSE)
