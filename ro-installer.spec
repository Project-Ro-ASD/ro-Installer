Name:           ro-installer
Version:        %{?app_version}%{!?app_version:3.2.0}
Release:        %{?app_release}%{!?app_release:1}%{?dist}
Summary:        Ro-ASD Installer
License:        MIT
URL:            https://github.com/Project-Ro-ASD/ro-Installer
Source0:        %{name}-%{version}.tar.gz
BuildArch:      x86_64

# Lazy expansion resolves buildsubdir after autosetup. Keep the appended Dart
# AOT snapshot intact without disabling ELF processing for the Flutter bundle.
%define __strip %{_builddir}/%{buildsubdir}/scripts/strip-preserve-dart.sh

# The Flutter SDK is supplied by the build wrapper or CI rather than being
# taken from the Fedora buildroot repositories.
BuildRequires:  clang
BuildRequires:  binutils
BuildRequires:  dbus-daemon
BuildRequires:  libsystemd.so.0()(64bit)
BuildRequires:  cmake
BuildRequires:  ninja-build
BuildRequires:  gtk3-devel
BuildRequires:  pkgconfig(gtk+-3.0)
BuildRequires:  python3
BuildRequires:  ripgrep
BuildRequires:  git
BuildRequires:  dracut
BuildRequires:  kmod
BuildRequires:  rsync
BuildRequires:  acl
BuildRequires:  util-linux
BuildRequires:  dosfstools
BuildRequires:  e2fsprogs
BuildRequires:  btrfs-progs
BuildRequires:  parted
BuildRequires:  ntfsprogs
BuildRequires:  ntfs-3g-libs
BuildRequires:  rsms-inter-fonts

Requires:       gtk3
Requires:       libX11
Requires:       polkit
Requires:       python3
Requires:       libsystemd.so.0()(64bit)
Requires:       systemd
Requires:       util-linux
Requires:       btrfs-progs
Requires:       dosfstools
Requires:       e2fsprogs
Requires:       gdisk
Requires:       %{_sbindir}/sgdisk
Requires:       parted
Requires:       %{_sbindir}/ntfsresize
Requires:       libntfs-3g.so.89()(64bit)
Requires:       rsync
Requires:       NetworkManager
Requires:       xdg-user-dirs
Requires:       %{_bindir}/udevadm
Requires:       dracut
Requires:       efibootmgr
Requires:       grub2-common
Requires:       grub2-efi-x64
Requires:       shim-x64

%description
Ro-Installer is the graphical and profile-driven system installer for Ro-ASD,
a Fedora KDE based Linux distribution. It provides staged disk preparation,
partitioning, formatting, prepared-filesystem deployment, target finalization,
bootloader setup, and technical post-install validation.

%prep
%autosetup -n %{name}-%{version}

%build
export CFLAGS="${CFLAGS:-} -Wno-error=unused-command-line-argument -Wno-unused-command-line-argument"
export CXXFLAGS="${CXXFLAGS:-} -Wno-error=unused-command-line-argument -Wno-unused-command-line-argument"
flutter pub get
# --define 'ro_manual_v2 1' (VM test builds only): turns the manual v2 install
# path on in the app and in the privileged backend. Default builds leave it off.
# --define 'ro_manual_v2_luks 1' (VM test builds only, with ro_manual_v2): LUKS
# encryption of new manual v2 partitions (app, backend and the helper's gate).
flutter build linux --release %{?ro_manual_v2:--dart-define=RO_MANUAL_V2=true} %{?ro_manual_v2_luks:--dart-define=RO_MANUAL_V2_LUKS=true}
dart compile exe %{?ro_manual_v2:-DRO_MANUAL_V2=true} bin/privileged_backend.dart -o ro-installer-backend %{?ro_manual_v2_luks:-DRO_MANUAL_V2_LUKS=true}

%check
bash scripts/check-stable.sh

%install
install -d %{buildroot}%{_libdir}/ro-installer
cp -a build/linux/x64/release/bundle/. %{buildroot}%{_libdir}/ro-installer/

install -d %{buildroot}%{_bindir}
ln -s ../%{_lib}/ro-installer/ro_installer %{buildroot}%{_bindir}/ro-installer
ln -s ../%{_lib}/ro-installer/ro_installer %{buildroot}%{_bindir}/ro_installer

install -Dm644 linux/ro-installer.desktop \
    %{buildroot}%{_datadir}/applications/ro-installer.desktop

install -d %{buildroot}%{_datadir}/icons
cp -a linux/icons/hicolor %{buildroot}%{_datadir}/icons/

install -Dm755 linux/ro-installer-launcher.sh \
    %{buildroot}%{_libexecdir}/ro-installer-launcher.sh

# Live session only: the installer icon on the desktop.
install -Dm755 linux/ro-installer-live-icon \
    %{buildroot}%{_libexecdir}/ro-installer-live-icon
install -Dm644 linux/ro-installer-live-icon.desktop \
    %{buildroot}%{_sysconfdir}/xdg/autostart/ro-installer-live-icon.desktop

install -Dm755 ro-installer-backend \
    %{buildroot}%{_libexecdir}/ro-installer-backend

install -Dm755 linux/ro-installer-session \
    %{buildroot}%{_libexecdir}/ro-installer-session

install -Dm755 linux/ro-installer-helper \
    %{buildroot}%{_libexecdir}/ro-installer-helper
%if 0%{?ro_manual_v2_luks}
sed -i 's/^MANUAL_V2_LUKS = False$/MANUAL_V2_LUKS = True/' %{buildroot}%{_libexecdir}/ro-installer-helper
grep -qx 'MANUAL_V2_LUKS = True' %{buildroot}%{_libexecdir}/ro-installer-helper
%endif

install -Dm644 linux/org.roasd.installer.helper.policy \
    %{buildroot}%{_datadir}/polkit-1/actions/org.roasd.installer.helper.policy

install -Dm644 linux/ro_installer_records.py \
    %{buildroot}%{_libexecdir}/ro_installer_records.py
install -Dm644 linux/ro_installer_gpt.py \
    %{buildroot}%{_libexecdir}/ro_installer_gpt.py
install -Dm644 linux/ro_installer_manual.py \
    %{buildroot}%{_libexecdir}/ro_installer_manual.py
install -Dm644 linux/ro_installer_systems.py \
    %{buildroot}%{_libexecdir}/ro_installer_systems.py
install -Dm644 linux/ro_installer_ntfs.py \
    %{buildroot}%{_libexecdir}/ro_installer_ntfs.py
install -Dm644 linux/ro_installer_linuxfs.py \
    %{buildroot}%{_libexecdir}/ro_installer_linuxfs.py
install -Dm644 linux/ro_installer_partition.py \
    %{buildroot}%{_libexecdir}/ro_installer_partition.py
install -Dm644 linux/ro-installer-observability.json \
    %{buildroot}%{_libexecdir}/ro-installer-observability.json
install -Dm755 linux/ro-installer-export \
    %{buildroot}%{_libexecdir}/ro-installer-export
install -Dm644 linux/90-ro-installer-luks.rules \
    %{buildroot}%{_prefix}/lib/udev/rules.d/90-ro-installer-luks.rules

%files
%license LICENSE
%doc README.md
%{_libdir}/ro-installer/
%{_bindir}/ro-installer
%{_bindir}/ro_installer
%{_datadir}/applications/ro-installer.desktop
%{_datadir}/icons/hicolor/*/apps/ro-installer.png
%{_libexecdir}/ro-installer-launcher.sh
%attr(0755,root,root) %{_libexecdir}/ro-installer-live-icon
%{_sysconfdir}/xdg/autostart/ro-installer-live-icon.desktop
%attr(0755,root,root) %{_libexecdir}/ro-installer-backend
%attr(0755,root,root) %{_libexecdir}/ro-installer-session
%attr(0755,root,root) %{_libexecdir}/ro-installer-export
%attr(0644,root,root) %{_libexecdir}/ro_installer_records.py
%attr(0644,root,root) %{_libexecdir}/ro_installer_gpt.py
%attr(0644,root,root) %{_libexecdir}/ro_installer_manual.py
%attr(0644,root,root) %{_libexecdir}/ro_installer_systems.py
%attr(0644,root,root) %{_libexecdir}/ro_installer_ntfs.py
%attr(0644,root,root) %{_libexecdir}/ro_installer_linuxfs.py
%attr(0644,root,root) %{_libexecdir}/ro_installer_partition.py
%attr(0644,root,root) %{_libexecdir}/ro-installer-observability.json
%attr(0755,root,root) %{_libexecdir}/ro-installer-helper
%attr(0644,root,root) %{_datadir}/polkit-1/actions/org.roasd.installer.helper.policy
%attr(0644,root,root) %{_prefix}/lib/udev/rules.d/90-ro-installer-luks.rules

%changelog
* Tue Dec 22 2026 Semih Murat <arslansemihmurat@gmail.com> - 3.2.0-1
- Kurulu sistemde root parolası kilitli; canlı oturumun ayarları, servis
  değişiklikleri ve canlı paketleri kurulu sisteme geçmiyor.
- İlk açılışta seçilen uygulamalar kurulabiliyor (Ro-Store ilk açılış durumu
  kopyalanmıyor); fstab ve kernel cmdline herkesçe okunabilir.
- "Bölüm değiştir" kurulu bir Ro-ASD'nin yerine kurabiliyor. Eski /boot
  bölümünün yalnız ona ait olduğu kanıtlanamazsa reddediyor ve nedenini yazıyor.
- Canlı oturumda masaüstünde kurulum simgesi.

* Thu Dec 17 2026 Semih Murat <arslansemihmurat@gmail.com> - 3.1.0-1
- Kurulum ekranı yalnız yüzdeyi ve canlı logu gösteriyor.
- Aşama çizgisinde parlamalar renk geçişiyle çiziliyor.
- Kurulu sistemde GRUB menüsü Ro temasıyla açılıyor.
- Kurulu sistemin /boot bölümü dosya yöneticisinde gizli; kök Btrfs
  etiketi "Ro-ASD".
- Görünen ad "Ro-ASD'yi Kur" / "Install Ro-ASD".

* Wed Dec 16 2026 Semih Murat <arslansemihmurat@gmail.com> - 3.0.2-1
- Ro-ASD kullanıcıya görünen metinleri düzeltildi.
- UEFI kurulumunda Ro-ASD önyükleme girdisi NVRAM'e yazılıyor.

* Thu Dec 10 2026 Semih Murat <arslansemihmurat@gmail.com> - 3.0.1-1
- Require libsystemd and libntfs-3g by soname instead of by file path, so dnf5
  resolves them without filelists metadata.

* Wed Dec 09 2026 Semih Murat <arslansemihmurat@gmail.com> - 3.0.0-1
- New interface and install engine; failure reasons are reported from the guest.
- Hide manual partitioning until manual v2 is enabled.
- Add the application icon.

* Sun Nov 01 2026 Semih Murat <arslansemihmurat@gmail.com> - 2.5.0-1
- Prepare a unique package identity for the merged P0 reliability changes.
- Align the package and displayed installer versions.

* Mon Oct 19 2026 Ro-ASD Team <contact@roasd.org> - 2.4.5-1
- Restore Plasma Setup first boot after Live copy (PR #25).
- Retain privileged helper, user-session GUI and live topology guards (PR #22-24).

* Tue Oct 06 2026 Ro-ASD Team <contact@roasd.org> - 2.4.4-1
- Fix release-job wiring for build-side RPM identity and digest outputs.

* Mon Oct 05 2026 Ro-ASD Team <contact@roasd.org> - 2.4.3-1
- Harden immutable GitHub Release state handling before publication.

* Mon Oct 05 2026 Ro-ASD Team <contact@roasd.org> - 2.4.2-1
- Harden SRPM release classification and test the manifest contract in CI.

* Mon Oct 05 2026 Ro-ASD Team <contact@roasd.org> - 2.4.1-1
- Fix immutable release SRPM classification check.

* Mon Apr 27 2026 Ro-ASD Team <contact@roasd.org> - 2.4.0-1
- RPM paketleme dosyasi eklendi.
- gdisk ve sgdisk bagimliliklari zorunlu hale getirildi.
- ntfsresize ve udevadm runtime bagimliliklari paket seviyesinde netlestirildi.
