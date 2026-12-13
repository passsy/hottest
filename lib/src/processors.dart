import 'dart:io';
import 'dart:math';

import 'package:hottest/src/windows_resources.dart';

/// The processors this process may use: [Platform.numberOfProcessors]
/// counts those of the machine, also in a container that may use fewer.
int availableProcessors() => Platform.isLinux ? linuxCpuLimits.processors : Platform.numberOfProcessors;

double availableCpuCapacity() => Platform.isLinux ? linuxCpuLimits.capacity : Platform.numberOfProcessors.toDouble();

/// Use the same affinity and quota snapshot for worker sizing and sampling.
final linuxCpuLimits = resolveLinuxCpuLimits(
  online: Platform.numberOfProcessors,
  status: _read('/proc/self/status'),
  procSelfCgroup: _read('/proc/self/cgroup'),
  readCpuMax: (dir) => _read('$dir/cpu.max'),
);

/// Parses `Cpus_allowed_list` from Linux `/proc/self/status` into the set of
/// allowed logical CPU IDs (e.g. `0-3,6` -> `{0, 1, 2, 3, 6}`).
Set<int>? parseAllowedCpuIds(String? status) {
  final raw = RegExp(r'^Cpus_allowed_list:\s*(\S+)', multiLine: true).firstMatch(status ?? '')?.group(1);
  if (raw == null || raw.isEmpty) {
    return null;
  }
  final ids = <int>{};
  for (final range in raw.split(',')) {
    final parts = range.split('-');
    if (parts.isEmpty || parts.length > 2) {
      return null;
    }
    final start = int.tryParse(parts[0]);
    final end = parts.length == 1 ? start : int.tryParse(parts[1]);
    if (start == null || end == null || end < start) {
      return null;
    }
    for (var id = start; id <= end; id++) {
      ids.add(id);
    }
  }
  return ids.isEmpty ? null : ids;
}

/// Parses the cgroup v2 hierarchy path from Linux `/proc/self/cgroup`
/// (the `0::<path>` entry), or null if absent.
String? parseCgroupV2Path(String? procSelfCgroup) {
  for (final line in (procSelfCgroup ?? '').split('\n')) {
    if (line.startsWith('0::')) {
      final path = line.substring(3).trim();
      return path.isEmpty ? '/' : path;
    }
  }
  return null;
}

/// Prefer the outermost equally tight quota so the sampled usage includes
/// siblings competing for the same CPU budget.
({int processors, double capacity, Set<int>? allowed, String? quotaDir}) resolveLinuxCpuLimits({
  required int online,
  required String? status,
  required String? procSelfCgroup,
  required String? Function(String dir) readCpuMax,
}) {
  final allowed = parseAllowedCpuIds(status);
  final capacity = min(online, allowed?.length ?? online);
  var limit = capacity.toDouble();
  String? quotaDir;
  var dir = '/sys/fs/cgroup';
  final path = parseCgroupV2Path(procSelfCgroup) ?? '/';
  for (final part in ['', ...path.split('/').where((part) => part.isNotEmpty)]) {
    if (part == '..') {
      break;
    }
    if (part.isNotEmpty) {
      dir = '$dir/$part';
    }
    final quota = _quota(readCpuMax(dir));
    if (quota != null && (quota < limit || (quota == limit && quotaDir == null))) {
      limit = quota;
      quotaDir = dir;
    }
  }
  return (processors: max(1, limit.ceil()), capacity: limit, allowed: allowed, quotaDir: quotaDir);
}

double? _quota(String? raw) {
  final parts = raw?.trim().split(RegExp(r'\s+'));
  if (parts == null || parts.length < 2) {
    return null;
  }
  final quota = int.tryParse(parts[0]);
  final period = int.tryParse(parts[1]);
  if (quota == null || period == null || quota <= 0 || period <= 0) {
    return null;
  }
  return quota / period;
}

String? _read(String path) {
  try {
    return File(path).readAsStringSync();
  } on FileSystemException {
    return null;
  }
}

int? _cachedMemoryBytes;
bool _memoryChecked = false;

/// Total physical (or container-capped) memory in bytes available to this
/// machine, or null when it cannot be determined.
int? availableMemoryBytes() {
  if (_memoryChecked) {
    return _cachedMemoryBytes;
  }
  _memoryChecked = true;
  if (Platform.isWindows) {
    return _cachedMemoryBytes = windowsPhysicalMemory();
  }
  if (Platform.isMacOS) {
    try {
      final result = Process.runSync('sysctl', ['-n', 'hw.memsize']);
      if (result.exitCode == 0) {
        _cachedMemoryBytes = int.tryParse((result.stdout as String).trim());
      }
    } on ProcessException {
      // Ignore; return null.
    }
    return _cachedMemoryBytes;
  }
  if (Platform.isLinux) {
    return _cachedMemoryBytes = usableMemoryBytes(
      meminfo: _read('/proc/meminfo'),
      memoryMax: _read('/sys/fs/cgroup/memory.max'),
    );
  }
  return null;
}

/// The smaller of `MemTotal` from `/proc/meminfo` and cgroup v2 `memory.max`,
/// in bytes, or null when neither is available.
int? usableMemoryBytes({String? meminfo, String? memoryMax}) {
  int? usable;
  final totalMatch = RegExp(r'^MemTotal:\s+(\d+)\s+kB', multiLine: true).firstMatch(meminfo ?? '');
  if (totalMatch != null) {
    final kb = int.tryParse(totalMatch.group(1)!);
    if (kb != null && kb > 0) {
      usable = kb * 1024;
    }
  }
  final maxBytes = int.tryParse((memoryMax ?? '').trim());
  if (maxBytes != null && maxBytes > 0) {
    usable = usable == null ? maxBytes : min(usable, maxBytes);
  }
  return usable;
}
