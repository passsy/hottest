import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:hottest/src/processors.dart';
import 'package:hottest/src/windows_resources.dart';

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
    this.systemMemoryBytes,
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
  /// unavailable (e.g. first sample).
  final double? systemCpuCores;

  /// Physical memory in use, including non-free cache pages on macOS.
  final int? systemMemoryBytes;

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
    this.schedule,
    required this.startMs,
    required this.endMs,
    required this.ms,
    required this.cpuMs,
    required this.outcome,
  });

  final String name;
  final String file;
  final int worker;
  final Map<String, Object>? schedule;
  final num startMs;
  final num endMs;
  final int ms;
  final int? cpuMs;
  final String outcome;

  Map<String, Object?> toJson() => {
    'name': name,
    'file': file,
    'worker': worker,
    'startMs': startMs.toInt(),
    'endMs': endMs.toInt(),
    'ms': ms,
    if (cpuMs != null) 'cpuMs': cpuMs,
    'outcome': outcome,
  };
}

/// Raw OS sample of one process.
typedef ProcessStat = ({int pid, int rssBytes, double pcpu, int cpuTimeMs});

/// Periodically samples CPU core usage and RSS memory of the coordinator,
/// all live worker processes, and total machine CPU with negligible overhead.
class ResourceMonitor {
  ResourceMonitor({
    required this.clock,
    required this.liveWorkers,
    this.interval = const Duration(milliseconds: 250),
    this.sampleMemory = false,
    num? processors,
  }) : cpuCapacity = processors?.toDouble() ?? availableCpuCapacity(),
       _systemCpu = _SystemCpuSampler(processors: processors?.ceil() ?? availableProcessors());

  final Stopwatch clock;
  final Iterable<({int workerId, int pid})> Function() liveWorkers;
  final Duration interval;
  final bool sampleMemory;
  final double cpuCapacity;
  final _SystemCpuSampler _systemCpu;

  double? clampSystemCpu(double? cores) => cores?.clamp(0.0, cpuCapacity);

  final List<ResourceSample> samples = [];
  final Map<int, ({int tMs, int cpuTimeMs})> _prev = {};

  Timer? _timer;
  Future<void>? _inFlight;
  bool _stopped = false;

  void start() {
    if (_timer != null) {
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
    _prev.removeWhere((processId, _) => processId != pid && !workersByPid.containsKey(processId));
    final tMs = clock.elapsedMilliseconds;
    final systemMemory = sampleMemory ? _systemMemoryBytes() : null;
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
    // Preserve raw system CPU without per-sample max against worker ps deltas
    // (Linux `ps time` has 1-second resolution and oscillates per 500ms sample;
    // AdaptiveWorkerScaler compares window averages instead).
    final systemCpu = clampSystemCpu(rawSystemCpu);
    samples.add(
      ResourceSample(
        tMs: tMs,
        cpuCores: totalCpu,
        rssBytes: totalRss,
        coordinatorCpuCores: coordinatorCpu,
        coordinatorRssBytes: coordinatorRss,
        workers: perWorker,
        systemCpuCores: systemCpu,
        systemMemoryBytes: systemMemory,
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

/// Samples total active CPU cores on Windows, macOS (via Mach `host_statistics`) and
/// Linux (via the tightest quota-bearing cgroup v2 `cpu.stat`, or `/proc/stat`
/// filtered to affinity-allowed CPUs).
class _SystemCpuSampler {
  _SystemCpuSampler({required this.processors});

  final int processors;
  ({int user, int system, int idle, int nice})? _prevMac;
  ({int active, int total})? _prevProc;
  ({int tMs, int usageUsec})? _prevCgroup;
  double? sample(int tMs) {
    if (Platform.isWindows) {
      return _sampleCounters(windowsSystemTimes(), processors);
    }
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
    final dir = linuxCpuLimits.quotaDir;
    if (dir != null) {
      final usageUsec = _readCgroupCpuUsec('$dir/cpu.stat');
      if (usageUsec != null) {
        final prev = _prevCgroup;
        _prevCgroup = (tMs: tMs, usageUsec: usageUsec);
        if (prev != null && tMs > prev.tMs && usageUsec >= prev.usageUsec) {
          return (usageUsec - prev.usageUsec) / ((tMs - prev.tMs) * 1000.0);
        }
        return null;
      }
    }
    return _sampleCounters(
      _readProcStatCpu(allowedCpus: linuxCpuLimits.allowed),
      linuxCpuLimits.allowed?.length ?? processors,
    );
  }

  double? _sampleCounters(({int active, int total})? now, int capacity) {
    if (now == null) {
      return null;
    }
    final prev = _prevProc;
    _prevProc = now;
    if (prev == null) {
      return null;
    }
    return procStatCpuCoresFromDelta(prev: prev, now: now, processors: capacity);
  }
}

/// Parses the aggregate `cpu` line (or affinity-allowed per-CPU lines) of
/// Linux `/proc/stat` into `(active, total)` kernel jiffies.
///
/// When [allowedCpus] is provided, sums only the per-CPU lines (`cpu<id>`)
/// belonging to [allowedCpus], falling back to the aggregate `cpu` line if
/// per-CPU entries are missing.
({int active, int total})? parseProcStatCpu(String content, {Set<int>? allowedCpus}) {
  ({int active, int total})? parseLine(String line) {
    final parts = line.trim().split(RegExp(r'\s+'));
    // cpu[N] user nice system idle [iowait irq softirq steal ...]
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

  if (allowedCpus != null && allowedCpus.isNotEmpty) {
    var active = 0;
    var total = 0;
    var matched = 0;
    for (final line in content.split('\n')) {
      if (!line.startsWith('cpu') || line.startsWith('cpu ')) {
        continue;
      }
      final space = line.indexOf(' ');
      if (space <= 3) {
        continue;
      }
      final id = int.tryParse(line.substring(3, space));
      if (id == null || !allowedCpus.contains(id)) {
        continue;
      }
      final parsed = parseLine(line);
      if (parsed != null) {
        active += parsed.active;
        total += parsed.total;
        matched++;
      }
    }
    if (matched > 0) {
      return (active: active, total: total);
    }
  }

  for (final line in content.split('\n')) {
    if (line.startsWith('cpu ')) {
      return parseLine(line);
    }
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

String? _readFileOrNull(String path) {
  try {
    return File(path).readAsStringSync();
  } on FileSystemException {
    return null;
  }
}

({int active, int total})? _readProcStatCpu({Set<int>? allowedCpus}) {
  final content = _readFileOrNull('/proc/stat');
  return content == null ? null : parseProcStatCpu(content, allowedCpus: allowedCpus);
}

int? _readCgroupCpuUsec(String path) {
  final content = _readFileOrNull(path);
  return content == null ? null : parseCgroupCpuUsec(content);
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
final int _macTaskSelf = DynamicLibrary.process().lookup<Uint32>('mach_task_self_').value;
final _machPortDeallocate = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Uint32, Uint32), int Function(int, int)>('mach_port_deallocate');
final _hostStatistics = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Uint32, Int32, Pointer<Uint32>, Pointer<Uint32>),
      int Function(int, int, Pointer<Uint32>, Pointer<Uint32>)
    >('host_statistics');

int? linuxUsedMemoryBytes(String meminfo) {
  final total = RegExp(r'^MemTotal:\s+(\d+)\s+kB', multiLine: true).firstMatch(meminfo);
  final available = RegExp(r'^MemAvailable:\s+(\d+)\s+kB', multiLine: true).firstMatch(meminfo);
  if (total == null || available == null) {
    return null;
  }
  final used = int.parse(total[1]!) - int.parse(available[1]!);
  return used < 0 ? null : used * 1024;
}

final _macPageSize = DynamicLibrary.process().lookupFunction<Int32 Function(), int Function()>('getpagesize')();

int? _systemMemoryBytes() {
  if (Platform.isWindows) {
    return windowsPhysicalMemory(used: true);
  }
  if (Platform.isLinux) {
    return linuxUsedMemoryBytes(_readFileOrNull('/proc/meminfo') ?? '');
  }
  if (Platform.isMacOS) {
    final total = availableMemoryBytes();
    if (total == null) {
      return null;
    }
    // HOST_VM_INFO, vm_statistics_data_t starts with free_count.
    return _macStatistics(2, 15, (info) => total - info[0] * _macPageSize);
  }
  return null;
}

({int user, int system, int idle, int nice})? _readMacHostCpuTicks() {
  return _macStatistics(
    _macHostCpuLoadInfo,
    _macHostCpuLoadInfoCount,
    (info) => (user: info[0], system: info[1], idle: info[2], nice: info[3]),
  );
}

T? _macStatistics<T>(int flavor, int words, T Function(Pointer<Uint32>) read) {
  final info = _macMalloc(words * 4).cast<Uint32>();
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
  final host = _machHostSelf();
  try {
    count.value = words;
    final kr = _hostStatistics(host, flavor, info, count);
    if (kr != 0 || count.value < words) {
      return null;
    }
    return read(info);
  } on Object {
    return null;
  } finally {
    if (host != 0) {
      _machPortDeallocate(_macTaskSelf, host);
    }
    _macFree(info.cast());
    _macFree(count.cast());
  }
}

/// Parses Linux `/proc/<pid>/stat` into a [ProcessStat] with 10ms tick
/// precision (`utime + stime`), avoiding `ps time`'s 1-second truncation.
ProcessStat? parseProcPidStat(
  String content, {
  required int pid,
  int clockTicksPerSecond = 100,
  int pageSizeBytes = 4096,
}) {
  final closeParen = content.lastIndexOf(')');
  if (closeParen < 0 || closeParen + 2 >= content.length) {
    return null;
  }
  // Fields after ') ' start at field 3 (state = index 0):
  // field 14 = utime (index 11), field 15 = stime (index 12), field 24 = rss pages (index 21).
  final fields = content.substring(closeParen + 2).trim().split(RegExp(r'\s+'));
  if (fields.length <= 21) {
    return null;
  }
  final utime = int.tryParse(fields[11]);
  final stime = int.tryParse(fields[12]);
  final rssPages = int.tryParse(fields[21]);
  if (utime == null || stime == null || rssPages == null || clockTicksPerSecond <= 0) {
    return null;
  }
  final cpuTimeMs = ((utime + stime) * 1000) ~/ clockTicksPerSecond;
  return (pid: pid, rssBytes: max(0, rssPages) * pageSizeBytes, pcpu: 0.0, cpuTimeMs: cpuTimeMs);
}

int? _linuxClockTicks;
int? _linuxPageSize;

void _initLinuxSysconf() {
  if (_linuxClockTicks != null && _linuxPageSize != null) {
    return;
  }
  int query(String name, int fallback) {
    try {
      final result = Process.runSync('getconf', [name]);
      if (result.exitCode == 0) {
        final parsed = int.tryParse((result.stdout as String).trim());
        if (parsed != null && parsed > 0) {
          return parsed;
        }
      }
    } on ProcessException {
      // Fall back to Linux defaults.
    }
    return fallback;
  }

  _linuxClockTicks ??= query('CLK_TCK', 100);
  _linuxPageSize ??= query('PAGESIZE', 4096);
}

Future<List<ProcessStat>> _readProcessStats(List<int> pids) async {
  if (Platform.isWindows) {
    return [for (final processId in pids) ?windowsProcessStat(processId)];
  }
  if (pids.isEmpty) {
    return const [];
  }
  if (Platform.isLinux) {
    _initLinuxSysconf();
    final stats = <ProcessStat>[];
    for (final processId in pids) {
      final raw = _readFileOrNull('/proc/$processId/stat');
      if (raw == null) {
        continue;
      }
      final parsed = parseProcPidStat(
        raw,
        pid: processId,
        clockTicksPerSecond: _linuxClockTicks!,
        pageSizeBytes: _linuxPageSize!,
      );
      if (parsed != null) {
        stats.add(parsed);
      }
    }
    if (stats.isNotEmpty) {
      return stats;
    }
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
