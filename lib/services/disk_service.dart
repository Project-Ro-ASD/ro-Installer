import 'dart:convert';
import 'command_runner.dart';
import 'disk_discovery.dart' as discovery;
export 'disk_discovery.dart'
    show DiskDiscoveryError, DiskDiscoveryException, DiskDiscoveryResult;
import 'storage_topology_guard.dart';

class DiskService {
  DiskService({CommandRunner? commandRunner})
    : _commandRunner = commandRunner ?? CommandRunner.instance;

  /// Varsayılan singleton erişimi (geriye uyumluluk için)
  static final DiskService instance = DiskService();

  final CommandRunner _commandRunner;

  // EFI System Partition GPT Type UUID (Standart)
  static const String _efiPartTypeUUID = 'c12a7328-f81f-11d2-ba4b-00a0c93ec93b';
  static const List<String> _supportedShrinkFs = ['ntfs', 'btrfs'];

  Future<discovery.DiskDiscoveryResult> discoverDisks() =>
      discovery.discoverDisks(_commandRunner);

  // Compatibility for existing callers: failures are explicit, never [].
  Future<List<Map<String, dynamic>>> getDisks() async {
    final result = await discoverDisks();
    if (!result.succeeded) {
      throw discovery.DiskDiscoveryException(result.error!);
    }
    return result.disks;
  }

  /// Seçilen disk hakkında detaylı bilgi toplar:
  /// - Diskte mevcut bir işletim sistemi var mı? (Windows/Linux)
  /// - Mevcut bir EFI System Partition (ESP) var mı?
  /// - Diskte ne kadar boş (unallocated) alan var?
  Future<Map<String, dynamic>> detectDiskDetails(String diskName) async {
    bool hasExistingOS = false;
    String detectedOS = '';
    bool hasEfiPartition = false;
    String efiPartitionName = '';
    int freeSpaceBytes = 0;
    int totalUsedBytes = 0;
    int totalDiskBytes = 0;
    int sectorSize = 512;
    int largestFreeContiguousBytes = 0;
    String bootMode = 'unknown';
    String partitionTable = 'unknown';
    String shrinkCandidatePartition = '';
    String shrinkCandidateFs = '';
    int shrinkCandidateSizeBytes = 0;
    final unsupportedStorageBlockers = <String>{};
    final unsupportedStorageDetails = <String>[];
    final partitions = <Map<String, dynamic>>[];

    try {
      bootMode = await _detectBootMode();

      // === ADIM 1: lsblk ile bölüm bilgilerini al ===
      final lsblkResult = await _commandRunner.run('lsblk', [
        '-J',
        '-b',
        '-o',
        'NAME,TYPE,FSTYPE,SIZE,START,PARTTYPE,PTTYPE,MOUNTPOINTS',
        diskName,
      ]);

      if (lsblkResult.exitCode == 0) {
        final Map<String, dynamic> parsed = jsonDecode(lsblkResult.stdout);
        if (parsed.containsKey('blockdevices')) {
          final devices = parsed['blockdevices'] as List<dynamic>;
          if (devices.isNotEmpty) {
            final disk = devices.first;
            totalDiskBytes = disk['size'] is int
                ? disk['size'] as int
                : int.tryParse(disk['size'].toString()) ?? 0;
            sectorSize = await _readSectorSize(diskName);
            partitionTable = (disk['pttype'] ?? 'unknown')
                .toString()
                .toLowerCase();
            final unsupportedTopology = collectUnsupportedStorageTopology(
              devices,
            );
            unsupportedStorageBlockers.addAll(unsupportedTopology.blockers);
            unsupportedStorageDetails.addAll(unsupportedTopology.details);

            if (disk.containsKey('children')) {
              final children = disk['children'] as List<dynamic>;
              bool foundNtfs = false;
              bool foundLinuxFs = false;

              for (var child in children) {
                final int partSize = child['size'] is int
                    ? child['size'] as int
                    : int.tryParse(child['size'].toString()) ?? 0;
                totalUsedBytes += partSize;

                final String fsType = (child['fstype'] ?? '')
                    .toString()
                    .toLowerCase();
                final String partType = (child['parttype'] ?? '')
                    .toString()
                    .toLowerCase();
                final String childName = child['name'].toString();
                final partPath = '/dev/$childName';
                final startSector = child['start'] is int
                    ? child['start'] as int
                    : int.tryParse((child['start'] ?? '').toString());
                final sectorCount = sectorSize > 0
                    ? ((partSize + sectorSize - 1) ~/ sectorSize)
                    : 0;
                final endSector = (startSector != null && sectorCount > 0)
                    ? startSector + sectorCount - 1
                    : null;
                final blkidType = await _readBlkidType(partPath);
                final normalizedFs = blkidType.isNotEmpty ? blkidType : fsType;

                bool isMountedAsLive = false;
                if (child.containsKey('mountpoints') &&
                    child['mountpoints'] != null) {
                  for (var mp in (child['mountpoints'] as List<dynamic>)) {
                    if (mp != null &&
                        (mp.toString().contains('/run/initramfs') ||
                            mp.toString().contains('/live'))) {
                      isMountedAsLive = true;
                    }
                  }
                }

                // NTFS algılama → Windows
                if (normalizedFs == 'ntfs') {
                  foundNtfs = true;
                }

                // Linux dosya sistemi algılama
                if (['ext4', 'btrfs', 'xfs', 'ext3'].contains(normalizedFs)) {
                  // Sadece Live ortamda mount edilmemiş olanları say (aksi halde Live USB'nin kendi bölümünü yakalar)
                  if (!isMountedAsLive) {
                    foundLinuxFs = true;
                  }
                }

                // EFI System Partition algılama (GPT Type UUID ile)
                if (partType == _efiPartTypeUUID || normalizedFs == 'vfat') {
                  // vfat tek başına yeterli değil, parttype ile teyit edilmeli
                  if (partType == _efiPartTypeUUID) {
                    hasEfiPartition = true;
                    efiPartitionName = partPath;
                  }
                }

                partitions.add({
                  'path': partPath,
                  'fsType': normalizedFs,
                  'partType': partType,
                  'sizeBytes': partSize,
                  'isEfi': partType == _efiPartTypeUUID,
                  'isMountedAsLive': isMountedAsLive,
                  'startSector': startSector,
                  'endSector': endSector,
                });
              }

              // OS kararını ver
              if (foundNtfs && hasEfiPartition) {
                hasExistingOS = true;
                detectedOS = 'Windows';
              } else if (foundNtfs) {
                hasExistingOS = true;
                detectedOS = 'Windows';
              } else if (foundLinuxFs) {
                hasExistingOS = true;
                detectedOS = 'Linux';
              }
            }
          }
        }
      }

      // === ADIM 2: Boş alan hesaplaması ===
      // sgdisk ile daha doğru sonuç alınır
      final sgdiskResult = await _commandRunner.run('sgdisk', ['-p', diskName]);
      if (sgdiskResult.exitCode == 0) {
        // sgdisk çıktısından "Total free space" satırını ara
        // Alternatif olarak lsblk'den basit hesaplama kullanılabilir
        freeSpaceBytes = totalDiskBytes - totalUsedBytes;
        if (freeSpaceBytes < 0) freeSpaceBytes = 0;
      } else {
        // sgdisk başarısız olursa lsblk verilerini kullan
        freeSpaceBytes = totalDiskBytes - totalUsedBytes;
        if (freeSpaceBytes < 0) freeSpaceBytes = 0;
      }
    } catch (e) {
      // Hata durumunda güvenli varsayılanlar
      freeSpaceBytes = 0;
    }

    final shrinkCandidate = _pickShrinkCandidate(partitions, detectedOS);
    if (shrinkCandidate != null) {
      shrinkCandidatePartition = shrinkCandidate['path'] as String;
      shrinkCandidateFs = shrinkCandidate['fsType'] as String;
      shrinkCandidateSizeBytes = shrinkCandidate['sizeBytes'] as int;
    }

    largestFreeContiguousBytes = _computeLargestFreeContiguousBytes(
      partitions,
      totalDiskBytes,
      sectorSize,
      partitionTable,
    );

    return {
      'hasExistingOS': hasExistingOS,
      'detectedOS': detectedOS,
      'hasEfiPartition': hasEfiPartition,
      'efiPartitionName': efiPartitionName,
      'freeSpaceBytes': freeSpaceBytes,
      'largestFreeContiguousBytes': largestFreeContiguousBytes,
      'bootMode': bootMode,
      'partitionTable': partitionTable,
      'shrinkCandidatePartition': shrinkCandidatePartition,
      'shrinkCandidateFs': shrinkCandidateFs,
      'shrinkCandidateSizeBytes': shrinkCandidateSizeBytes,
      'unsupportedStorageBlockers': unsupportedStorageBlockers.toList()..sort(),
      'unsupportedStorageDetails': unsupportedStorageDetails,
    };
  }

  Future<String> _detectBootMode() async {
    final result = await _commandRunner.run('test', [
      '-d',
      '/sys/firmware/efi',
    ]);
    return result.exitCode == 0 ? 'uefi' : 'bios';
  }

  Future<String> _readBlkidType(String device) async {
    final result = await _commandRunner.run('blkid', [
      '-s',
      'TYPE',
      '-o',
      'value',
      device,
    ]);
    if (result.exitCode != 0) {
      return '';
    }
    return result.stdout.trim().toLowerCase();
  }

  Future<int> _readSectorSize(String device) async {
    final result = await _commandRunner.run('blockdev', ['--getss', device]);
    if (result.exitCode != 0) {
      return 512;
    }
    return int.tryParse(result.stdout.trim()) ?? 512;
  }

  Map<String, dynamic>? _pickShrinkCandidate(
    List<Map<String, dynamic>> partitions,
    String detectedOS,
  ) {
    if (partitions.isEmpty) {
      return null;
    }

    final candidates =
        partitions
            .where(
              (part) =>
                  _supportedShrinkFs.contains(part['fsType']) &&
                  part['isEfi'] != true &&
                  part['isMountedAsLive'] != true,
            )
            .toList()
          ..sort(
            (a, b) => ((b['sizeBytes'] as int?) ?? 0).compareTo(
              (a['sizeBytes'] as int?) ?? 0,
            ),
          );

    if (candidates.isEmpty) {
      return null;
    }

    if (detectedOS == 'Windows') {
      return candidates.cast<Map<String, dynamic>>().firstWhere(
        (part) => part['fsType'] == 'ntfs',
        orElse: () => candidates.first,
      );
    }

    if (detectedOS == 'Linux') {
      return candidates.first;
    }

    return candidates.first;
  }

  int _computeLargestFreeContiguousBytes(
    List<Map<String, dynamic>> partitions,
    int totalDiskBytes,
    int sectorSize,
    String partitionTable,
  ) {
    if (sectorSize <= 0 || totalDiskBytes <= 0) {
      return 0;
    }

    final sorted =
        partitions
            .where(
              (part) => part['startSector'] is int && part['endSector'] is int,
            )
            .cast<Map<String, dynamic>>()
            .toList()
          ..sort(
            (a, b) =>
                (a['startSector'] as int).compareTo(b['startSector'] as int),
          );

    final totalSectors = totalDiskBytes ~/ sectorSize;
    if (totalSectors <= 0) {
      return 0;
    }

    final firstUsable = partitionTable == 'gpt' ? 34 : 0;
    final lastUsable = partitionTable == 'gpt'
        ? totalSectors - 34
        : totalSectors - 1;
    if (lastUsable <= firstUsable) {
      return 0;
    }

    var cursor = firstUsable;
    var largest = 0;
    for (final part in sorted) {
      final start = part['startSector'] as int;
      final end = part['endSector'] as int;
      if (start > cursor) {
        final freeSectors = start - cursor;
        if (freeSectors > largest) {
          largest = freeSectors;
        }
      }
      if (end + 1 > cursor) {
        cursor = end + 1;
      }
    }

    if (lastUsable >= cursor) {
      final tailFree = lastUsable - cursor + 1;
      if (tailFree > largest) {
        largest = tailFree;
      }
    }

    return largest * sectorSize;
  }

}
