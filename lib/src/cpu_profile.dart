import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/perfetto_trace.dart';
import 'package:hottest/src/progress.dart';
import 'package:vm_service/vm_service.dart';

/// Microseconds between profiler samples, overridable via
/// `HOTTEST_PROFILE_PERIOD`. Defaults to 250 us (4 kHz, matching DevTools'
/// medium rate) so short tests and files produce usable flame charts.
String get profilePeriod => Platform.environment['HOTTEST_PROFILE_PERIOD'] ?? '250';

/// Samples the CPU of a worker across all of its isolates through its VM
/// service, for `HOTTEST_PROFILE`.
///
/// Startup samples are preserved (samples are never cleared on attach).
/// Exiting isolates are drained on `PauseExit` (pure Dart isolates and
/// `Isolate.spawn` children inside Flutter) or via [drainIsolate] before a
/// spawned Flutter lightweight engine is killed, and any remaining live
/// isolates (including the main isolate) are drained in [stop].
class CpuProfiler {
  CpuProfiler._(this._service, {required this.workerId, required this.pid});

  final VmService _service;
  final int workerId;
  final int pid;

  /// The samples of each function, by its name.
  final Map<String, _FunctionCost> _costs = {};
  int total = 0;

  /// Decoded Perfetto samples for this worker, deduplicated across drains.
  final List<PerfettoSample> _samples = [];
  final Set<(int pid, int tid, int timestampNs)> _seenSamples = {};

  /// Timeline slices (declare, test files, individual tests) for this worker.
  final List<PerfettoSlice> _slices = [];

  StreamSubscription<Event>? _debugSubscription;
  final Map<String, Future<void>> _draining = {};
  final Set<Future<void>> _inFlight = {};
  final Map<String, int> _lastSampleTimestampUs = {};
  bool _stopped = false;
  bool _closed = false;

  bool get isStopped => _stopped;

  /// Adds a timeline [slice] to this worker's Perfetto `"Tests"` track.
  void addSlice(PerfettoSlice slice) {
    _slices.add(slice);
  }

  /// All samples and timeline slices collected for this worker, for merging
  /// into `profile.perfetto-trace`.
  PerfettoWorkerTrace get workerTrace =>
      (workerId: workerId, pid: pid, samples: List.unmodifiable(_samples), slices: List.unmodifiable(_slices));

  static Future<CpuProfiler> start(
    VmService service, {
    required int workerId,
    required int pid,
    String? period,
    bool setPeriod = true,
  }) async {
    if (setPeriod) {
      try {
        await service.setFlag('profile_period', period ?? profilePeriod);
      } on RPCError {
        // Fall back to the CLI flag if setFlag is rejected.
      }
    }
    try {
      await service.setFlag('pause_isolates_on_exit', 'true');
    } on RPCError {
      // Pure Dart also sets --pause-isolates-on-exit on the command line.
    }
    try {
      await service.streamListen(EventStreams.kDebug);
    } on RPCError catch (e) {
      if (e.code != RPCErrorKind.kStreamAlreadySubscribed.code) {
        rethrow;
      }
    }
    final profiler = CpuProfiler._(service, workerId: workerId, pid: pid);
    profiler._debugSubscription = service.onDebugEvent.listen(profiler._onDebugEvent);
    // Catch any isolate that already paused on exit before the Debug stream
    // listener attached.
    final vm = await service.getVM();
    for (final ref in vm.isolates ?? const <IsolateRef>[]) {
      final id = ref.id;
      if (id == null) {
        continue;
      }
      try {
        final isolate = await service.getIsolate(id);
        if (isolate.pauseEvent?.kind == EventKind.kPauseExit) {
          unawaited(profiler._handlePauseExit(id));
        }
      } on SentinelException {
        // Isolate already exited.
      } on RPCError {
        // Isolate already exited or unavailable.
      }
    }
    return profiler;
  }

  void _onDebugEvent(Event event) {
    if (event.kind != EventKind.kPauseExit) {
      return;
    }
    final id = event.isolate?.id;
    if (id == null) {
      return;
    }
    unawaited(_handlePauseExit(id));
  }

  Future<void> _track(Future<void> Function() action) {
    late final Future<void> task;
    task = action().whenComplete(() => _inFlight.remove(task));
    _inFlight.add(task);
    return task;
  }

  Future<void> _handlePauseExit(String isolateId) => _track(() async {
    try {
      if (!_stopped) {
        await _drainIsolateSerialized(isolateId);
      }
    } finally {
      await _resumeSafe(isolateId);
    }
  });

  /// Drains CPU samples from [isolateId] before it is terminated.
  Future<void> drainIsolate(String isolateId) => _track(() async {
    if (_stopped) {
      return;
    }
    await _drainIsolateSerialized(isolateId);
  });

  Future<void> _drainIsolateSerialized(String isolateId) {
    final previous = _draining[isolateId];
    final next = (previous ?? Future<void>.value()).then((_) => _doDrain(isolateId));
    _draining[isolateId] = next;
    return next.whenComplete(() {
      if (identical(_draining[isolateId], next)) {
        _draining.remove(isolateId);
      }
    });
  }

  Future<void> _doDrain(String isolateId) async {
    try {
      final lastTimestampUs = _lastSampleTimestampUs[isolateId];
      final origin = lastTimestampUs == null ? 0 : lastTimestampUs + 1;
      final perfetto = await _service.getPerfettoCpuSamples(
        isolateId,
        timeOriginMicros: origin,
        timeExtentMicros: 1 << 62,
      );
      try {
        await _service.clearCpuSamples(isolateId);
      } on SentinelException {
        // Isolate exited between getPerfettoCpuSamples and clearCpuSamples.
      } on RPCError {
        // Isolate exited or service closed.
      }
      final trace = perfetto.samples;
      if (trace != null) {
        _recordSamples(isolateId, decodePerfettoSamples(base64Decode(trace)), lastTimestampUs: lastTimestampUs);
      }
    } on SentinelException {
      // Isolate already exited.
    } on RPCError catch (e) {
      if (!_isIgnorableRpcError(e)) {
        warn('CPU samples of isolate $isolateId failed: $e');
      }
    } catch (e, stackTrace) {
      if (!_closed) {
        warn('CPU samples of the worker failed: $e\n$stackTrace');
      }
    }
  }

  void _recordSamples(String isolateId, List<PerfettoSample> samples, {int? lastTimestampUs}) {
    var maxTimestampUs = lastTimestampUs;
    for (final sample in samples) {
      final timestampUs = sample.timestampNs ~/ 1000;
      if (lastTimestampUs != null && timestampUs <= lastTimestampUs) {
        continue;
      }
      if (maxTimestampUs == null || timestampUs > maxTimestampUs) {
        maxTimestampUs = timestampUs;
      }
      if (!_seenSamples.add((sample.pid, sample.tid, sample.timestampNs))) {
        continue;
      }
      _samples.add(sample);
      total++;
      final stack = sample.stack;
      if (stack.isEmpty) {
        continue;
      }
      // Perfetto callstacks are ordered root-to-leaf (stack.last is self).
      final names = [for (final frame in stack) frame.toProfileName()];
      for (final name in names.toSet()) {
        _costs.putIfAbsent(name, _FunctionCost.new).inclusive++;
      }
      _costs[names.last]!.self++;
      for (var k = 1; k < names.length; k++) {
        final callers = _costs[names[k]]!.callers;
        callers.update(names[k - 1], (v) => v + 1, ifAbsent: () => 1);
      }
    }
    if (maxTimestampUs != null) {
      _lastSampleTimestampUs[isolateId] = maxTimestampUs;
    }
  }

  Future<void> _resumeSafe(String isolateId) async {
    try {
      await _service.resume(isolateId);
    } on SentinelException {
      // Isolate already exited.
    } on RPCError {
      // Isolate is not paused, already exited, or service closed.
    } catch (_) {
      // Connection closed while worker was exiting.
    }
  }

  /// Drains any remaining live isolates, writes the profile JSON and compact
  /// Perfetto trace to [path], and stops accumulating new samples while
  /// keeping `PauseExit` resume active until [close] is called.
  Future<void> stop(String path, {bool drainLive = true}) async {
    if (_stopped) {
      return;
    }
    while (_inFlight.isNotEmpty) {
      await Future.wait(List.of(_inFlight));
    }
    if (drainLive && !_closed) {
      try {
        final vm = await _service.getVM();
        for (final ref in vm.isolates ?? const <IsolateRef>[]) {
          final id = ref.id;
          if (id == null) {
            continue;
          }
          await _drainIsolateSerialized(id);
          try {
            final isolate = await _service.getIsolate(id);
            if (isolate.pauseEvent?.kind == EventKind.kPauseExit) {
              await _resumeSafe(id);
            }
          } on SentinelException {
            // Isolate already exited.
          } on RPCError {
            // Isolate already exited or unavailable.
          }
        }
      } on RPCError {
        // Worker exited before stop() queried the VM.
      } catch (e, stackTrace) {
        if (!_closed) {
          warn('CPU samples of the worker failed: $e\n$stackTrace');
        }
      }
    }
    _stopped = true;
    while (_inFlight.isNotEmpty) {
      await Future.wait(List.of(_inFlight));
    }
    File(path)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'total': total,
          'self': {
            for (final MapEntry(key: name, value: cost) in _costs.entries)
              if (cost.self > 0) name: cost.self,
          },
          'inclusive': {for (final MapEntry(key: name, value: cost) in _costs.entries) name: cost.inclusive},
          'callers': {
            for (final MapEntry(key: name, value: cost) in _costs.entries)
              if (cost.callers.isNotEmpty) name: cost.callers,
          },
        }),
      );
    final perfettoBytes = encodePerfettoTrace(workers: [workerTrace]);
    File(path.replaceFirst(RegExp(r'\.json$'), '.perfetto-trace')).writeAsBytesSync(perfettoBytes);
  }

  /// Cancels the debug event subscription once the worker has finished exiting.
  Future<void> close() async {
    _stopped = true;
    _closed = true;
    await _debugSubscription?.cancel();
    _debugSubscription = null;
  }
}

bool _isIgnorableRpcError(RPCError error) {
  return error.code == RPCErrorKind.kIsolateMustBeRunnable.code ||
      error.code == RPCErrorKind.kServiceDisappeared.code ||
      error.code == RPCErrorKind.kConnectionDisposed.code ||
      error.code == RPCErrorKind.kServerError.code;
}

/// How many samples a function appeared in, counted by [CpuProfiler].
class _FunctionCost {
  /// Samples with the function on top of the stack.
  int self = 0;

  /// Samples with the function anywhere on the stack, once per sample.
  int inclusive = 0;

  /// The functions that called it, with how many samples saw each call.
  final Map<String, int> callers = {};
}
