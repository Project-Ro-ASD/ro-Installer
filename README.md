# Ro-Installer

**English** · [Türkçe](README.tr.md)

![Ro-Installer icon](assets/branding/roasd-app-icon.png)

Ro-Installer is the system installer of Ro-ASD, a Linux distribution based on Fedora
KDE. It runs in the Ro-ASD live session, copies the prepared system to the disk you
choose, makes it bootable and checks the result. In the live session it appears as
"Install Ro-ASD".

It does not build ISO images, choose kernels or create user accounts. Those belong to
other parts of Ro-ASD.

**Contents:**
[Status](#status) ·
[Install modes](#install-modes) ·
[Before you install](#before-you-install) ·
[Architecture](#architecture) ·
[Safety measures](#safety-measures) ·
[Known limits](#known-limits-and-open-work) ·
[Contributing](#contributing) ·
[Testing](#testing) ·
[Building and releasing](#building-and-releasing) ·
[Repository map](#repository-map)

## Status

| Topic | State |
|---|---|
| Version described here | 3.2.0. See [releases](https://github.com/Project-Ro-ASD/ro-Installer/releases) for the current one |
| Works | Whole disk, free space, replace a partition, shrink a partition |
| Not available yet | Manual partitioning (visible in the list, cannot be selected), disk encryption |
| Tested in virtual machines | 3.0.0 passed 25 of 25 runs (manual partitioning excluded), including installs beside a real Windows 11 with Secure Boot on and off. Linux installs beside another Linux used a **fake** Ubuntu partition |
| Tested for 3.2.0 | A clean install and replacing an installed Ro-ASD. The full 3.0.0 set was not repeated |
| **Not tested systematically** | **Physical computers**, including NVMe disks, vendor UEFI firmware and external USB disks |

This program erases and resizes partitions. Back up anything you cannot lose before
you use it.

## Install modes

| Mode | What happens | What stays |
|---|---|---|
| Whole disk | The selected disk is erased and partitioned again | Other disks |
| Free space | Three new partitions are created inside one unallocated area | Every existing partition |
| Replace a partition | One partition you pick and confirm is erased and its space is used | Every other partition; an existing EFI partition is reused |
| Shrink | An NTFS (typically Windows `C:`), ext4 or single-disk Btrfs partition is made smaller and Ro-ASD goes into the freed end | The files in the shrunk partition and every other partition |

Every mode creates the same layout:

| Partition | File system | Size | Mounted at |
|---|---|---|---|
| EFI | FAT32 | 512 MiB. Replace and shrink reuse the disk's existing one | `/boot/efi` |
| Boot | ext4 | 2 GiB | `/boot` |
| Root | Btrfs, label `Ro-ASD` | the rest, at least 40 GiB | subvolumes for `/`, `/home`, `/var/log`, `/var/cache`, `/var/tmp` |

There is no swap partition; the installed system uses ZRAM. Windows and Linux systems
found on EFI partitions are added to the boot menu.

The interface is available in 12 languages, including the right-to-left languages
Arabic and Persian.

## Before you install

**You need** an x86_64 computer that starts in UEFI mode and about 43 GiB of space.
Every mode except whole disk also needs a GPT partition table. The live image must be
Ro-ASD 44; the installer checks this.

**When installing beside Windows:**

1. Back up your files.
2. Turn off BitLocker or "Device encryption" and wait until decryption has finished.
   Save the recovery key somewhere else first.
3. Turn off Fast Startup.
4. Shut Windows down completely; do not use sleep or hibernation.

If you skip steps 2 to 4, the installer refuses to shrink the partition and says why.
After a shrink, Windows may check its disk once on the next start.

**When a disk is refused:** the installer rejects the disk the live system runs from,
disks in use, read-only disks and disks the kernel marks as removable. To see the last
one, run this; `RM` must be `0`:

```bash
lsblk -d -o NAME,SIZE,MODEL,TRAN,RM
```

**When an installation fails:** the screen shows the reason and whether the disk was
touched. Export the log from that screen and copy it to a USB stick before you restart;
files saved in the live session disappear.

## Architecture

### The main idea

The window you see has no permission to write to a disk. It can only describe what the
user wants. A small program running as root reads the disk **again**, works out the
plan **itself** and starts the installation only when both plans are identical.

```mermaid
flowchart TD
    UI["Interface (Flutter)<br/>normal user"]
    PK["polkit<br/>asks for authorization"]
    H["ro-installer-helper (Python)<br/>root: checks the request, the disk and the plan"]
    W["Read-only workers (Python)<br/>GPT, file systems, other systems"]
    S["ro-installer-session (Python)<br/>root: private mounts, lock, child processes"]
    B["ro-installer-backend (compiled Dart)<br/>root: the nine stages"]
    T["System tools<br/>sfdisk, mkfs, rsync, dracut, grub2"]

    UI -->|"one JSON request"| PK --> H
    H --> W
    H -->|"approved plan"| S --> B
    B -->|"command requests"| S
    S --> T
    H -->|"progress and result"| UI
```

### Parts and responsibilities

| Part | Runs as | Responsibility | Source |
|---|---|---|---|
| Interface | user | Questions, summary, confirmation, progress, log export | [`lib/ui`](lib/ui), [`lib/state`](lib/state) |
| Helper client | user | Starts the helper through `pkexec`, checks every answer | [`lib/services/helper_client.dart`](lib/services/helper_client.dart) |
| Helper | root | The security boundary: validates requests, identifies the disk, recomputes plans, holds the lock | [`linux/ro-installer-helper`](linux/ro-installer-helper) |
| GPT worker | root, read-only | Reads both copies of the partition table, computes layouts and fingerprints | [`linux/ro_installer_gpt.py`](linux/ro_installer_gpt.py) |
| Partition worker | root, read-only | Decides which partitions can be replaced, shrunk or used, and why not | [`linux/ro_installer_manual.py`](linux/ro_installer_manual.py) |
| Systems worker | root, read-only | Finds Windows and Linux on EFI partitions | [`linux/ro_installer_systems.py`](linux/ro_installer_systems.py) |
| Shrink engines | root | Check and resize NTFS, ext4 and Btrfs | [`linux/ro_installer_ntfs.py`](linux/ro_installer_ntfs.py), [`linux/ro_installer_linuxfs.py`](linux/ro_installer_linuxfs.py) |
| Session | root | Isolates mounts, blocks sleep and shutdown, runs every command | [`linux/ro-installer-session`](linux/ro-installer-session) |
| Engine | root | Runs the nine stages | [`lib/services/install_service.dart`](lib/services/install_service.dart), [`lib/services/install_stages`](lib/services/install_stages) |
| Records | root | Structured log without command lines or secrets | [`linux/ro_installer_records.py`](linux/ro_installer_records.py) |

The plan models exist twice, in Dart and in Python. This is deliberate: each side
calculates on its own, and tests compare the two.

### What happens during an installation

1. The user picks a disk. The helper checks it and returns its identity: path, device
   number, size and the kernel's disk sequence number.
2. The user picks a mode. The helper reads the partition table and lists the possible
   choices, with a reason for each refusal.
3. The summary shows what will be erased, what stays and which systems were found. The
   user confirms.
4. The interface sends that exact plan. The helper takes the lock, reads the disk again
   and compares.
5. The session starts the engine. Before stage 1, a read-only check confirms the tools,
   the live system's version, the required files and the space that is really needed.
6. Just before the first write, the engine stops and asks for permission (`ready`). The
   helper checks the disk and the plan **once more** and answers `continue`. If anything
   changed, nothing is written.
7. The nine stages run. The interface reports success only after the helper confirms it;
   reaching 100% is not enough.

### The nine stages

| # | Stage | What it does |
|---|---|---|
| 1 | Disk preparation | Refuses a target that is in use |
| 2 | Partitioning | Shrinks if planned, then writes the partition table and verifies it |
| 3 | Formatting | Creates FAT32, ext4 and Btrfs, only on verified partitions |
| 4 | Mounting | Creates the subvolumes and mounts the target under `/mnt` |
| 5 | Copying | Copies the running live system with `rsync`, leaving out other mounts and live data |
| 6 | Finalization | Removes live-session leftovers and the installer, locks the root password, writes `fstab` |
| 7 | Bootloader | Builds the initramfs, boot entries, GRUB menu and the "Ro-ASD" UEFI entry |
| 8 | Validation | Reads the installed system back and fails the installation if something is wrong |
| 9 | Cleanup | Writes SELinux labels and unmounts everything it mounted |

User accounts, host name, time zone and keyboard are set on the first start by Ro-ASD's
own setup, not here.

Protocol fields, limits and plan formats are in the
[engineering reference](docs/engineering-reference.md).

## Safety measures

| Risk | Measure | Where |
|---|---|---|
| Writing to the wrong disk | The disk's full identity is checked at selection, at the start and again just before the first write | `validate_device` in the helper |
| Erasing the disk in use | Every mount, swap area, loop device and overlay is traced back to its disk; if one cannot be resolved, the installation is refused | `Topology` in the helper |
| The disk changes after confirmation | In every mode that keeps partitions, the plan is tied to a SHA-256 fingerprint of the partition table. In whole disk mode it is tied to the disk's identity | GPT worker |
| Damaging another partition | Every table entry outside the plan is fingerprinted and must stay the same | GPT worker, stage 2 |
| A manipulated interface | It cannot send commands, paths, tool options or environment variables; unknown fields are refused | `parse_request` in the helper |
| Unwanted root access | One polkit action for one program; an administrator must authorize; no `sudo` rule and no graphical program running as root in normal use | [`linux/org.roasd.installer.helper.policy`](linux/org.roasd.installer.helper.policy) |
| Two installations at once | One kernel lock, held until the last child process ends | `InstallerLock`, session |
| Damaging a Windows or Linux file system | Only clean volumes are shrunk. No `--force`, no automatic repair. The new table is written only after the smaller file system is verified | Shrink engines |
| Stopping a resize halfway | A running resize or table write is never timed out or killed | Session |
| Sleep or shutdown during installation | A `logind` inhibitor is held; without it the installation does not start | Session |
| Touching the live session's mounts | The installation runs in a private mount namespace and removes only its own mounts; no forced or lazy unmount | Session, [`lib/services/mount_session.dart`](lib/services/mount_session.dart) |
| An incomplete copy | Any final `rsync` error fails the installation | Stage 5 |
| Another system no longer starts | EFI folders are removed only when it is proven that they belong to the replaced system. `EFI/Microsoft` and `EFI/Boot` are never removed | Helper, `leftover_cleanup.dart` |
| Live settings reaching the installed system | Root is locked and live services and packages are removed; the critical points are checked again | Stages 6 and 8 |
| Personal data in logs | Records hold fixed codes and numbers. Shown error lines are redacted. Nothing is sent anywhere | Records, helper |

The common rule is: **when in doubt, refuse.** A refusal before the first write leaves
the disk as it was.

### What these measures cannot do

- An installation cannot be undone or cancelled once writing has started.
- They do not protect against a power cut, failing hardware or another malicious root
  process.
- Redaction cannot recognize every possible secret. Read a log before you share it.

## Known limits and open work

### Limits today

- **Real hardware:** there is no systematic test record. This is the most important gap.
- **Beside an existing Fedora or Ro-ASD:** shrinking is refused because both systems use
  the same folder, `EFI/fedora`. Replacing works only when that folder is proven to
  belong to the system being replaced.
- **Interrupted replacement:** if replacing an installed Ro-ASD is interrupted after the
  old system was erased, trying the same replacement again can be refused. The whole
  disk mode still works.
- **Removable disks:** a disk the kernel marks as removable cannot be the target.
- **Refused storage:** LUKS, BitLocker, LVM, RAID and Btrfs across several disks. XFS can
  be replaced but not shrunk.
- **Platform:** x86_64 with UEFI only. There is no BIOS/MBR or ARM support.
- **Root size:** the 40 GiB minimum is a temporary safety value, not a measured need.
- **Several EFI partitions:** replace and shrink are refused on such a disk.

### Where help is useful

| Area | What is needed | Difficulty |
|---|---|---|
| Hardware reports | Try it on a computer without important data and report the model, firmware, disk type and result | Easy |
| Translations | Native speakers to review the machine-translated languages | Easy |
| Disk too small ([issue 101](https://github.com/Project-Ro-ASD/ro-Installer/issues/101)) | Say it while choosing the disk, not after pressing Install | Medium |
| Accessibility | Screen reader, keyboard use and contrast checks | Medium |
| VM tests in CI | The QEMU scenarios are run by hand today | Medium |
| Minimum root size | Measurements that justify a lower value | Medium |
| Retry after interruption | Recognize an unfinished replacement safely | Hard |
| Manual partitioning | Finish testing v2 before it is turned on | Hard |
| Encryption (LUKS) | The code is behind a build option and needs testing | Hard |

For a hard item, open an issue and agree on the approach before writing code.

## Contributing

You can write issues and pull requests in English or Turkish.

### Setting up

Development happens on Fedora; Fedora 44 is the reference. CI uses Flutter 3.47.6.

```bash
sudo dnf install git clang cmake ninja-build gtk3-devel python3 ripgrep rsync acl dosfstools e2fsprogs btrfs-progs parted gdisk ntfsprogs ntfs-3g-libs dracut kmod dbus-daemon rsms-inter-fonts
```

```bash
git clone https://github.com/Project-Ro-ASD/ro-Installer.git
```

```bash
cd ro-Installer && flutter pub get
```

You can open the interface with `flutter run -d linux`. Disk checks and installations
also need the root helper, which only the RPM installs. **Do not try installations on
your own computer; use a virtual machine.**

### Workflow

1. Open an issue for anything larger than a small fix.
2. Fork the repository and create a branch from `main`.
3. Keep the change to one subject and add a test that fails without it.
4. Run the checks below.
5. Open a pull request that says:
   - what the user will notice,
   - what the risk for disks or booting is,
   - what you tested, and **what you did not test**.

### Which test for which change

| You changed | Run at least |
|---|---|
| Interface | `flutter analyze`, `flutter test test/ui` |
| Texts | `flutter test test/l10n`, `dart run tool/i18n_audit.dart` |
| A stage | `flutter test test/services`, plus a VM installation |
| Helper or a worker | The matching `test/scripts/*_test.py`, plus a VM installation |
| Partitioning, shrinking or booting | All of the above, plus the VM scenarios for that mode |
| Packaging | `scripts/01-build-rpm.sh` |
| Anything, before the pull request | `bash scripts/check-stable.sh` |

### Rules for code that touches a disk

- **Refuse when unsure.** Never turn an unreadable or unexpected answer into "probably
  fine".
- **Do not trust the interface.** The helper must read and calculate again.
- **Change both sides.** A plan rule in Dart needs the same rule in Python, and a test
  that compares them.
- **Pass arguments as a list.** Do not build shell commands from text, and do not use
  wildcards with devices.
- **Check first, write later.** All read-only checks come before the `ready` step.
- **Do not weaken a check to make a test pass.** If a check is wrong, explain why in the
  pull request.
- **Do not add `--force`, automatic repair, forced unmounts or a time limit on a running
  resize.**
- **Do not log** command output, file names, passwords or full environment values.
- **Never use a real disk in a test.** Use temporary files, fake commands or QEMU.

### Other rules

- Every text the user sees needs a key in all 12 files in [`assets/i18n`](assets/i18n).
  Do not write visible text directly in the code.
- Error messages should say what happened and what the user can do next.
- In the spec, do not add a file path from outside `/usr/bin` and `/usr/sbin` as a
  `Requires`; use the library's soname. File paths elsewhere can make installation with
  `dnf5` fail.
- `flutter` commands may rewrite `pubspec.lock`. Commit it only when you changed a
  dependency.
- Do not commit local planning notes, build output, logs, ISO files, VM disks or RPM
  files.
- Only the Markdown files listed in
  [`scripts/check-source-policy.py`](scripts/check-source-policy.py) are accepted. When
  you change this README, change [the Turkish one](README.tr.md) too.

### Reporting a problem

Open an [issue](https://github.com/Project-Ro-ASD/ro-Installer/issues) with the
installer version, the install mode, the computer and disk type, what you expected,
what happened and the exported log. Remove personal data first.

For a **security problem**, do not publish the details. Open an issue that only says you
have a security report, and a maintainer will arrange how to send it.

## Testing

The full local check covers shell and Python syntax, the Python tests, Flutter analysis
and tests, translations and packaging rules. None of them writes to a real disk:

```bash
bash scripts/check-stable.sh
```

VM scenarios install the built RPM in a live Ro-ASD, install to a disposable disk image,
start the result and check it. They need KVM, `qemu-system-x86`, `qemu-img`,
`edk2-ovmf`, a built RPM and a Ro-ASD test ISO, which this repository does not
provide:

```bash
scripts/test-qemu-boot-menu.sh --scenario t1 --iso /path/to/compose-test.iso
```

| Scenarios | Cover |
|---|---|
| `t1`–`t5`, `v1` | Whole disk, free space, boot menu, UEFI entry, live image on an internal disk |
| `w1` | Free space beside a real Windows |
| `r1`–`r6` | Replacing a partition; `r6` replaces an installed Ro-ASD |
| `s1`–`s6` | Shrinking NTFS, including hibernated Windows and power loss |
| `l1`–`l5` | Shrinking ext4 and Btrfs, refusing XFS |
| `u1`–`u17` | Manual partitioning v2; needs a special test build |

Add `--secure-boot` to test with Secure Boot. The Windows scenarios need your own
Windows disk image. Each scenario is described at the top of
[the script](scripts/test-qemu-boot-menu.sh); results go to `outputs/vm/`.

## Building and releasing

Build an RPM and a source RPM in `rpm-outputs/`:

```bash
scripts/01-build-rpm.sh
```

CI builds and checks the RPM on Fedora 44 for every pull request. For a release, the
version must be the same in `pubspec.yaml`, `ro-installer.spec` and the tag. Pushing a
`vX.Y.Z` tag starts [the release workflow](.github/workflows/release.yml), which builds,
attests and publishes the files.

**Pushing a tag is publishing.** Only maintainers do it. A published version is never
changed or reused; a mistake is fixed in a new version.

## Repository map

| Path | Contents |
|---|---|
| [`lib/ui`](lib/ui) | Screens, install mode questions and visual components |
| [`lib/models`](lib/models) | Plans, disk snapshots and size calculations |
| [`lib/services`](lib/services) | Helper client, engine, command runner, logs |
| [`lib/services/install_stages`](lib/services/install_stages) | The nine stages |
| [`bin`](bin) | Entry point of the root engine |
| [`linux`](linux) | Helper, workers, session, polkit policy and desktop files |
| [`assets/i18n`](assets/i18n) | Translations |
| [`scripts`](scripts) | Builds, checks and VM tests |
| [`test`](test) | Dart tests; Python tests are in `test/scripts` |
| [`docs`](docs) | Engineering reference and one retained technical report |

Good starting points for reading the code: `handle()` in
[`linux/ro-installer-helper`](linux/ro-installer-helper), then
[`lib/services/install_service.dart`](lib/services/install_service.dart), then
[`lib/ui/steps/disk_step.dart`](lib/ui/steps/disk_step.dart).

## License

[MIT](LICENSE)
