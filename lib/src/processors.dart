import 'dart:io';
import 'dart:math';

/// The processors this process may use: [Platform.numberOfProcessors]
/// counts those of the machine, also in a container that may use fewer.
int availableProcessors() {
  if (!Platform.isLinux) {
    return Platform.numberOfProcessors;
  }
  return usableProcessors(
    online: Platform.numberOfProcessors,
    status: _read('/proc/self/status'),
    cpuMax: _read('/sys/fs/cgroup/cpu.max'),
  );
}

String? _read(String path) {
  try {
    return File(path).readAsStringSync();
  } on FileSystemException {
    return null;
  }
}

/// The fewest of [online] processors, those the `Cpus_allowed_list` of
/// [status] (`/proc/self/status`) allows, and the quota of [cpuMax] (cgroup
/// v2 `cpu.max`, like `800000 100000` for 8).
int usableProcessors({required int online, String? status, String? cpuMax}) {
  var usable = online;
  final allowed = RegExp(r'^Cpus_allowed_list:\s*(\S+)', multiLine: true).firstMatch(status ?? '')?.group(1);
  if (allowed != null) {
    var count = 0;
    for (final range in allowed.split(',')) {
      final [first, ...rest] = range.split('-').map(int.parse).toList();
      count += (rest.isEmpty ? first : rest.single) - first + 1;
    }
    usable = min(usable, count);
  }
  final [quota, period, ...] = [...(cpuMax ?? '').trim().split(' '), '', ''];
  final quotaUs = int.tryParse(quota);
  final periodUs = int.tryParse(period);
  if (quotaUs != null && periodUs != null && periodUs > 0) {
    usable = min(usable, max(1, (quotaUs / periodUs).ceil()));
  }
  return max(1, usable);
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

/// The share of memory, from 0 to 100, the system can still hand out without
/// compressing or swapping, or null when it cannot be read.
Future<int?> freeMemoryPercent() async {
  if (Platform.isMacOS) {
    try {
      // The level the kernel's memory pressure is based on.
      final result = await Process.run('sysctl', ['-n', 'kern.memorystatus_level']);
      return result.exitCode == 0 ? int.tryParse((result.stdout as String).trim()) : null;
    } on ProcessException {
      return null;
    }
  }
  if (Platform.isLinux) {
    return linuxFreeMemoryPercent(
      meminfo: _read('/proc/meminfo'),
      memoryMax: _read('/sys/fs/cgroup/memory.max'),
      memoryCurrent: _read('/sys/fs/cgroup/memory.current'),
    );
  }
  return null;
}

/// `MemAvailable` of [meminfo] against `MemTotal`, or the room left below a
/// cgroup v2 [memoryMax] by [memoryCurrent] when that is less.
int? linuxFreeMemoryPercent({String? meminfo, String? memoryMax, String? memoryCurrent}) {
  int? kb(String name) {
    final match = RegExp('^$name:\\s+(\\d+)\\s+kB', multiLine: true).firstMatch(meminfo ?? '');
    return match == null ? null : int.parse(match.group(1)!) * 1024;
  }

  final total = kb('MemTotal');
  final available = kb('MemAvailable');
  double? percent = total != null && available != null && total > 0 ? available / total : null;
  final limit = int.tryParse((memoryMax ?? '').trim());
  final used = int.tryParse((memoryCurrent ?? '').trim());
  if (limit != null && used != null && limit > 0) {
    final inCgroup = max(0, limit - used) / limit;
    percent = percent == null ? inCgroup : min(percent, inCgroup);
  }
  return percent == null ? null : (percent * 100).round().clamp(0, 100);
}
