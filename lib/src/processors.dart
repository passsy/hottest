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
