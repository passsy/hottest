import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:hottest/src/processors.dart';

/// One point-in-time CPU and RAM sample across the coordinator, all live
/// worker processes, and (when available) total system CPU.
class ResourceSample {
  const ResourceSample({
    required this.tMs,
    required this.cpuCores,
    required this.rssBytes,
    required this.coordinatorCpuCores,
    required this.coordinatorRssBytes,
    required this.workers,
    this.systemCpuCores,
  });

  /// Milliseconds since the test run started.
  final int tMs;

  /// Sum of active CPU cores across all live workers during this interval.
  final double cpuCores;

  /// Sum of resident memory (RSS) in bytes across all live workers.
  final int rssBytes;

  /// Active CPU cores used by the hottest coordinator process.
  final double coordinatorCpuCores;

  /// Resident memory (RSS) in bytes of the hottest coordinator process.
  final int coordinatorRssBytes;

  /// Per-worker CPU cores and RSS bytes, keyed by worker id.
  final Map<int, ({double cpuCores, int rssBytes})> workers;

  /// Total active CPU cores across the entire machine (or container cgroup)
  /// during this interval, including processes outside hottest, or null when
  /// unavailable (e.g. first sample or Windows).
  final double? systemCpuCores;

  Map<String, Object?> toJson() => {
    'tMs': tMs,
    'cpuCores': _round2(cpuCores),
    'rssBytes': rssBytes,
    'coordinatorCpuCores': _round2(coordinatorCpuCores),
    'coordinatorRssBytes': coordinatorRssBytes,
    if (systemCpuCores != null) 'systemCpuCores': _round2(systemCpuCores!),
    'workers': {
      for (final MapEntry(:key, :value) in workers.entries)
        '$key': {'cpuCores': _round2(value.cpuCores), 'rssBytes': value.rssBytes},
    },
  };
}

/// Execution span of one test on a worker, relative to the run clock.
class TestTimelineEntry {
  const TestTimelineEntry({
    required this.name,
    required this.file,
    required this.worker,
    required this.startMs,
    required this.endMs,
    required this.ms,
    required this.cpuMs,
    required this.outcome,
  });

  final String name;
  final String file;
  final int worker;
  final int startMs;
  final int endMs;
  final int ms;
  final int? cpuMs;
  final String outcome;

  Map<String, Object?> toJson() => {
    'name': name,
    'file': file,
    'worker': worker,
    'startMs': startMs,
    'endMs': endMs,
    'ms': ms,
    if (cpuMs != null) 'cpuMs': cpuMs,
    'outcome': outcome,
  };
}

/// Raw OS sample of one process from `ps`.
typedef ProcessStat = ({int pid, int rssBytes, double pcpu, int cpuTimeMs});

/// Periodically samples CPU core usage and RSS memory of the coordinator,
/// all live worker processes, and total machine CPU with negligible overhead.
class ResourceMonitor {
  ResourceMonitor({
    required this.clock,
    required this.liveWorkers,
    this.interval = const Duration(milliseconds: 250),
    int? processors,
  }) : _processors = processors ?? availableProcessors(),
       _systemCpu = _SystemCpuSampler(processors: processors ?? availableProcessors());

  final Stopwatch clock;
  final Iterable<({int workerId, int pid})> Function() liveWorkers;
  final Duration interval;
  final int _processors;
  final _SystemCpuSampler _systemCpu;

  final List<ResourceSample> samples = [];
  final Map<int, ({int tMs, int cpuTimeMs})> _prev = {};

  Timer? _timer;
  Future<void>? _inFlight;
  bool _stopped = false;

  void start() {
    if (Platform.isWindows || _timer != null) {
      return;
    }
    _stopped = false;
    _triggerSample();
    _timer = Timer.periodic(interval, (_) => _triggerSample());
  }

  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
    await _inFlight;
  }

  void _triggerSample() {
    if (_stopped || _inFlight != null) {
      return;
    }
    _inFlight = _sample().whenComplete(() => _inFlight = null);
  }

  Future<void> _sample() async {
    final workersByPid = <int, int>{};
    for (final entry in liveWorkers()) {
      workersByPid[entry.pid] = entry.workerId;
    }
    final pids = [pid, ...workersByPid.keys];
    final tMs = clock.elapsedMilliseconds;
    final rawSystemCpu = _systemCpu.sample(tMs);
    final stats = await _readProcessStats(pids);
    if (stats.isEmpty) {
      return;
    }
    var totalCpu = 0.0;
    var totalRss = 0;
    var coordinatorCpu = 0.0;
    var coordinatorRss = 0;
    final perWorker = <int, ({double cpuCores, int rssBytes})>{};
    for (final stat in stats) {
      final previous = _prev[stat.pid];
      final double cpuCores;
      if (previous != null && tMs > previous.tMs && stat.cpuTimeMs >= previous.cpuTimeMs) {
        cpuCores = (stat.cpuTimeMs - previous.cpuTimeMs) / (tMs - previous.tMs);
      } else {
        cpuCores = max(0.0, stat.pcpu / 100.0);
      }
      _prev[stat.pid] = (tMs: tMs, cpuTimeMs: stat.cpuTimeMs);

      if (stat.pid == pid) {
        coordinatorCpu = cpuCores;
        coordinatorRss = stat.rssBytes;
        continue;
      }
      final workerId = workersByPid[stat.pid];
      if (workerId == null) {
        continue;
      }
      totalCpu += cpuCores;
      totalRss += stat.rssBytes;
      perWorker[workerId] = (cpuCores: cpuCores, rssBytes: stat.rssBytes);
    }
    final systemCpu = rawSystemCpu == null
        ? null
        : min(_processors.toDouble(), max(rawSystemCpu, totalCpu + coordinatorCpu));
    samples.add(
      ResourceSample(
        tMs: tMs,
        cpuCores: totalCpu,
        rssBytes: totalRss,
        coordinatorCpuCores: coordinatorCpu,
        coordinatorRssBytes: coordinatorRss,
        workers: perWorker,
        systemCpuCores: systemCpu,
      ),
    );
  }

  double get avgCpuCores {
    if (samples.isEmpty) {
      return 0;
    }
    return samples.fold<double>(0, (sum, s) => sum + s.cpuCores) / samples.length;
  }

  double get peakCpuCores => samples.fold<double>(0, (best, s) => max(best, s.cpuCores));

  int get peakRssBytes => samples.fold<int>(0, (best, s) => max(best, s.rssBytes));

  int get avgRssBytes {
    if (samples.isEmpty) {
      return 0;
    }
    return samples.fold<int>(0, (sum, s) => sum + s.rssBytes) ~/ samples.length;
  }

  Map<String, Object?> toJson({
    required int processors,
    required int workers,
    required int totalMs,
    required int testsMs,
    required List<TestTimelineEntry> tests,
  }) => {
    'meta': {
      'processors': processors,
      'workers': workers,
      'totalMs': totalMs,
      'testsMs': testsMs,
      'avgCpuCores': _round2(avgCpuCores),
      'peakCpuCores': _round2(peakCpuCores),
      'avgRssBytes': avgRssBytes,
      'peakRssBytes': peakRssBytes,
    },
    'samples': [for (final sample in samples) sample.toJson()],
    'tests': [for (final entry in tests) entry.toJson()],
  };
}

/// Samples total active CPU cores on macOS (via Mach `host_statistics`) and
/// Linux (via `/sys/fs/cgroup/cpu.stat` when cgroup-throttled, or `/proc/stat`).
class _SystemCpuSampler {
  _SystemCpuSampler({required this.processors});

  final int processors;
  ({int user, int system, int idle, int nice})? _prevMac;
  ({int active, int total})? _prevProc;
  ({int tMs, int usageUsec})? _prevCgroup;

  double? sample(int tMs) {
    if (Platform.isMacOS) {
      return _sampleMac();
    }
    if (Platform.isLinux) {
      return _sampleLinux(tMs);
    }
    return null;
  }

  double? _sampleMac() {
    final now = _readMacHostCpuTicks();
    if (now == null) {
      return null;
    }
    final prev = _prevMac;
    _prevMac = now;
    if (prev == null) {
      return null;
    }
    return macCpuCoresFromTickDelta(prev: prev, now: now, processors: processors);
  }

  double? _sampleLinux(int tMs) {
    if (processors < Platform.numberOfProcessors) {
      final usageUsec = _readCgroupCpuUsec();
      if (usageUsec != null) {
        final prev = _prevCgroup;
        _prevCgroup = (tMs: tMs, usageUsec: usageUsec);
        if (prev != null && tMs > prev.tMs && usageUsec >= prev.usageUsec) {
          return (usageUsec - prev.usageUsec) / ((tMs - prev.tMs) * 1000.0);
        }
        return null;
      }
    }
    final now = _readProcStatCpu();
    if (now == null) {
      return null;
    }
    final prev = _prevProc;
    _prevProc = now;
    if (prev == null) {
      return null;
    }
    return procStatCpuCoresFromDelta(prev: prev, now: now, processors: processors);
  }
}

/// Parses the aggregate `cpu` line of Linux `/proc/stat` into `(active, total)`
/// kernel jiffies.
({int active, int total})? parseProcStatCpu(String content) {
  for (final line in content.split('\n')) {
    if (!line.startsWith('cpu ')) {
      continue;
    }
    final parts = line.trim().split(RegExp(r'\s+'));
    // cpu user nice system idle [iowait irq softirq steal ...]
    if (parts.length < 5) {
      return null;
    }
    final fields = [for (final p in parts.skip(1)) int.tryParse(p)];
    if (fields.take(4).any((v) => v == null)) {
      return null;
    }
    final user = fields[0]!;
    final nice = fields[1]!;
    final system = fields[2]!;
    final idle = fields[3]!;
    final iowait = fields.length > 4 ? (fields[4] ?? 0) : 0;
    final irq = fields.length > 5 ? (fields[5] ?? 0) : 0;
    final softirq = fields.length > 6 ? (fields[6] ?? 0) : 0;
    final steal = fields.length > 7 ? (fields[7] ?? 0) : 0;
    final active = user + nice + system + irq + softirq + steal;
    final total = active + idle + iowait;
    return (active: active, total: total);
  }
  return null;
}

/// Parses `usage_usec <n>` from Linux cgroup v2 `/sys/fs/cgroup/cpu.stat`.
int? parseCgroupCpuUsec(String content) {
  final match = RegExp(r'^usage_usec\s+(\d+)', multiLine: true).firstMatch(content);
  return match == null ? null : int.tryParse(match.group(1)!);
}

/// Computes active CPU cores from two `/proc/stat` snapshots.
double? procStatCpuCoresFromDelta({
  required ({int active, int total}) prev,
  required ({int active, int total}) now,
  required int processors,
}) {
  final dActive = now.active - prev.active;
  final dTotal = now.total - prev.total;
  if (dTotal <= 0 || dActive < 0) {
    return null;
  }
  return (dActive / dTotal).clamp(0.0, 1.0) * processors;
}

/// Computes active CPU cores from two macOS `HOST_CPU_LOAD_INFO` tick snapshots,
/// handling unsigned 32-bit counter wraparound.
double? macCpuCoresFromTickDelta({
  required ({int user, int system, int idle, int nice}) prev,
  required ({int user, int system, int idle, int nice}) now,
  required int processors,
}) {
  final dUser = (now.user - prev.user) & 0xFFFFFFFF;
  final dSystem = (now.system - prev.system) & 0xFFFFFFFF;
  final dIdle = (now.idle - prev.idle) & 0xFFFFFFFF;
  final dNice = (now.nice - prev.nice) & 0xFFFFFFFF;
  final dActive = dUser + dSystem + dNice;
  final dTotal = dActive + dIdle;
  if (dTotal <= 0) {
    return null;
  }
  return (dActive / dTotal).clamp(0.0, 1.0) * processors;
}

({int active, int total})? _readProcStatCpu() {
  try {
    return parseProcStatCpu(File('/proc/stat').readAsStringSync());
  } on FileSystemException {
    return null;
  }
}

int? _readCgroupCpuUsec() {
  try {
    return parseCgroupCpuUsec(File('/sys/fs/cgroup/cpu.stat').readAsStringSync());
  } on FileSystemException {
    return null;
  }
}

const _macHostCpuLoadInfo = 3; // HOST_CPU_LOAD_INFO
const _macHostCpuLoadInfoCount = 4; // CPU_STATE_MAX (user, system, idle, nice)

final _macMalloc = DynamicLibrary.process().lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>(
  'malloc',
);
final _macFree = DynamicLibrary.process().lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
  'free',
);
final _machHostSelf = DynamicLibrary.process().lookupFunction<Uint32 Function(), int Function()>('mach_host_self');
final _hostStatistics = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Uint32, Int32, Pointer<Uint32>, Pointer<Uint32>),
      int Function(int, int, Pointer<Uint32>, Pointer<Uint32>)
    >('host_statistics');

({int user, int system, int idle, int nice})? _readMacHostCpuTicks() {
  if (!Platform.isMacOS) {
    return null;
  }
  final info = _macMalloc(_macHostCpuLoadInfoCount * 4).cast<Uint32>();
  final count = _macMalloc(4).cast<Uint32>();
  if (info == nullptr || count == nullptr) {
    if (info != nullptr) {
      _macFree(info.cast());
    }
    if (count != nullptr) {
      _macFree(count.cast());
    }
    return null;
  }
  try {
    count.value = _macHostCpuLoadInfoCount;
    final kr = _hostStatistics(_machHostSelf(), _macHostCpuLoadInfo, info, count);
    if (kr != 0 || count.value < _macHostCpuLoadInfoCount) {
      return null;
    }
    return (user: info[0], system: info[1], idle: info[2], nice: info[3]);
  } on Object {
    return null;
  } finally {
    _macFree(info.cast());
    _macFree(count.cast());
  }
}

Future<List<ProcessStat>> _readProcessStats(List<int> pids) async {
  if (pids.isEmpty) {
    return const [];
  }
  try {
    final result = await Process.run('ps', ['-o', 'pid=,rss=,pcpu=,time=', '-p', pids.join(',')]);
    if (result.exitCode != 0 && (result.stdout as String).trim().isEmpty) {
      return const [];
    }
    return parsePsOutput(result.stdout as String);
  } on ProcessException {
    return const [];
  }
}

/// Parses `ps -o pid=,rss=,pcpu=,time=` output lines.
List<ProcessStat> parsePsOutput(String output) {
  final stats = <ProcessStat>[];
  for (final rawLine in output.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) {
      continue;
    }
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length < 4) {
      continue;
    }
    final processId = int.tryParse(parts[0]);
    final rssKb = int.tryParse(parts[1]);
    final pcpu = double.tryParse(parts[2].replaceAll(',', '.'));
    final cpuTimeMs = parsePsTimeMs(parts[3]);
    if (processId == null || rssKb == null || pcpu == null || cpuTimeMs == null) {
      continue;
    }
    stats.add((pid: processId, rssBytes: rssKb * 1024, pcpu: pcpu, cpuTimeMs: cpuTimeMs));
  }
  return stats;
}

/// Parses `ps` cumulative CPU time (`MM:SS.cc`, `HH:MM:SS`, `D-HH:MM:SS`)
/// into milliseconds.
int? parsePsTimeMs(String raw) {
  final normalized = raw.trim().replaceAll(',', '.');
  if (normalized.isEmpty) {
    return null;
  }
  var days = 0;
  var rest = normalized;
  final dash = rest.indexOf('-');
  if (dash >= 0) {
    final parsedDays = int.tryParse(rest.substring(0, dash));
    if (parsedDays == null) {
      return null;
    }
    days = parsedDays;
    rest = rest.substring(dash + 1);
  }
  final parts = rest.split(':');
  final double? seconds;
  final int? minutes;
  final int? hours;
  if (parts.length == 2) {
    hours = 0;
    minutes = int.tryParse(parts[0]);
    seconds = double.tryParse(parts[1]);
  } else if (parts.length == 3) {
    hours = int.tryParse(parts[0]);
    minutes = int.tryParse(parts[1]);
    seconds = double.tryParse(parts[2]);
  } else {
    return null;
  }
  if (hours == null || minutes == null || seconds == null) {
    return null;
  }
  return (((days * 24 + hours) * 60 + minutes) * 60 * 1000 + (seconds * 1000)).round();
}

double _round2(double value) => (value * 100).roundToDouble() / 100;
