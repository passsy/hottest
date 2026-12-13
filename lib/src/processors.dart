import 'dart:io';
import 'dart:math';

/// The processors this process may use: [Platform.numberOfProcessors]
/// counts those of the machine, also in a container that may use fewer.
int availableProcessors() {
  if (!Platform.isLinux) {
    return Platform.numberOfProcessors;
  }
  final quotaDir = resolveQuotaCgroupDir(
    procSelfCgroup: _read('/proc/self/cgroup'),
    readCpuMax: (dir) => _read('$dir/cpu.max'),
  );
  return usableProcessors(
    online: Platform.numberOfProcessors,
    status: _read('/proc/self/status'),
    cpuMax: quotaDir == null ? _read('/sys/fs/cgroup/cpu.max') : _read('$quotaDir/cpu.max'),
  );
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

/// Walks from this process's cgroup v2 directory up to [cgroupRoot] and
/// returns the nearest directory whose `cpu.max` defines a finite numeric
/// quota, or null if no cgroup CPU quota applies.
String? resolveQuotaCgroupDir({
  required String? procSelfCgroup,
  required String? Function(String dir) readCpuMax,
  String cgroupRoot = '/sys/fs/cgroup',
}) {
  final rel = parseCgroupV2Path(procSelfCgroup);
  if (rel == null) {
    return null;
  }
  final root = cgroupRoot.endsWith('/') ? cgroupRoot.substring(0, cgroupRoot.length - 1) : cgroupRoot;
  var current = rel == '/' ? root : '$root$rel';
  while (true) {
    final raw = readCpuMax(current);
    if (raw != null) {
      final parts = raw.trim().split(RegExp(r'\s+'));
      final quotaUs = parts.isNotEmpty ? int.tryParse(parts[0]) : null;
      final periodUs = parts.length > 1 ? int.tryParse(parts[1]) : null;
      if (quotaUs != null && periodUs != null && quotaUs > 0 && periodUs > 0) {
        return current;
      }
    }
    if (current == root) {
      return null;
    }
    final slash = current.lastIndexOf('/');
    if (slash < root.length) {
      current = root;
    } else {
      current = current.substring(0, slash);
    }
  }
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
