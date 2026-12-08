import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/progress.dart';
import 'package:vm_service/vm_service.dart';

/// Samples the CPU of a worker through its VM service, for `HOTTEST_PROFILE`.
///
/// The samples are read once, when the worker exits. Reading them while
/// tests run pauses the isolate long enough that real-time timeouts in the
/// tests fire, which changed what they did. The VM keeps the latest samples
/// in a ring buffer, so a long run keeps its end.
class CpuProfiler {
  CpuProfiler(this._service, this._isolateId);

  final VmService _service;
  final String _isolateId;

  /// The samples of each function, by its name.
  final Map<String, _FunctionCost> _costs = {};
  int total = 0;

  static Future<CpuProfiler> start(VmService service, String isolateId) async {
    // Microseconds between samples, `HOTTEST_PROFILE_PERIOD`: a single short
    // test needs more than the default gives.
    await service.setFlag('profile_period', Platform.environment['HOTTEST_PROFILE_PERIOD'] ?? '4000');
    await service.clearCpuSamples(isolateId);
    return CpuProfiler(service, isolateId);
  }

  Future<void> _drain() async {
    try {
      final samples = await _service.getCpuSamples(_isolateId, 0, 1 << 62);
      await _service.clearCpuSamples(_isolateId);
      final functions = samples.functions ?? const [];
      final names = [for (final f in functions) _name(f)];
      for (final sample in samples.samples ?? const <CpuSample>[]) {
        final stack = sample.stack ?? const [];
        total++;
        if (stack.isEmpty) {
          continue;
        }
        for (final name in {for (final i in stack) names[i]}) {
          _costs.putIfAbsent(name, _FunctionCost.new).inclusive++;
        }
        _costs[names[stack.first]]!.self++;
        for (var k = 0; k + 1 < stack.length; k++) {
          final callers = _costs[names[stack[k]]]!.callers;
          callers.update(names[stack[k + 1]], (v) => v + 1, ifAbsent: () => 1);
        }
      }
    } catch (e, stackTrace) {
      warn('CPU samples of the worker failed: $e\n$stackTrace');
    }
  }

  Future<void> stop(String path) async {
    await _drain();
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
  }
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

String _name(ProfileFunction function) {
  final f = function.function;
  if (f is FuncRef) {
    final owner = f.owner;
    var prefix = '';
    if (owner is ClassRef) {
      prefix = '${owner.name}.';
    } else if (owner is FuncRef) {
      prefix = '${owner.name}.';
    }
    final library = function.resolvedUrl ?? '';
    final file = library.split('/').last;
    return '$prefix${f.name} ($file)';
  }
  if (f is NativeFunction) {
    return 'native ${f.name}';
  }
  return '$f';
}
