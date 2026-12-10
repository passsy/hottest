import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/cli/watch.dart';
import 'package:hottest/src/cpu_profile.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/project/test_assets.dart';
import 'package:hottest/src/project/test_files.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/static_state.dart';
import 'package:vm_service/vm_service.dart' as vm;
import 'package:vm_service/vm_service_io.dart' as vm_io;

const protocolPrefix = '\u0001HOTTEST ';

class Worker {
  Worker._(this.id, this._process) {
    // A worker that exits on its own before its exit code arrives closes the
    // pipe under the next command, like EXIT at the end of a run. Its exit
    // code tells, the write error would crash hottest after all tests passed.
    _process.stdin.done.ignore();
    _process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(_onLine);
    _process.stderr.transform(utf8.decoder).listen(_log.write);
    _process.exitCode.then((code) {
      _exited = true;
      _engineClosed?.complete();
      _engineClosed = null;
      if (!_ready.isCompleted) {
        _ready.completeError(StateError('worker $id exited with $code before ready:\n$_log'));
      }
      while (_pending.isNotEmpty) {
        _pending.removeFirst().complete(
          TestResult(0, ['worker $id exited with $code'], _log.toString(), infraFailure: true),
        );
      }
      if (!_bye.isCompleted) {
        _bye.complete();
      }
    });
  }

  static Future<Worker> start(
    WorkerId id,
    Sdk sdk,
    File dill,
    Options options,
    Set<String>? files, {
    bool locate = false,
    bool defaultBinding = false,
  }) async {
    if (!sdk.isFlutter) {
      final process = await Process.start(
        sdk.dart,
        [
          '--enable-vm-service=0',
          '--disable-service-auth-codes',
          '--no-dds',
          '--enable-asserts',
          ...?options.dartFlags?.split(' ').where((it) => it.isNotEmpty),
          '--packages=$packageConfigPath',
          dill.path,
        ],
        environment: {
          ...?testConfigEnvironment,
          if (files != null) 'HOTTEST_FILES': files.join('\n'),
          if (!locate) 'HOTTEST_LOCATE': 'false',
          if (options.allowNetwork) 'HOTTEST_ALLOW_NETWORK': 'true',
          if (options.isolatePerFile) 'HOTTEST_ISOLATION': options.isolation.name,
        },
      );
      return Worker._(id, process);
    }
    final process = await Process.start(
      sdk.tester,
      [
        // Hot reload and the static state reads need it, and it costs no
        // measurable time.
        '--vm-service-port=0',
        '--disable-service-auth-codes',
        '--icu-data-file-path=${sdk.icu}',
        '--enable-checked-mode',
        '--verify-entry-points',
        '--enable-software-rendering',
        '--skia-deterministic-rendering',
        '--non-interactive',
        '--use-test-fonts',
        '--disable-asset-fonts',
        if (profileDirectory != null) '--enable-dart-profiling',
        if (options.dartFlags != null) '--dart-flags=${options.dartFlags}',
        '--packages=$packageConfigPath',
        '--flutter-assets-dir=$testAssetsDirectory',
        dill.path,
      ],
      environment: {
        'FLUTTER_TEST': 'true',
        // flutter test always runs its tests with --chain-stack-traces.
        'HOTTEST_CHAIN_STACK_TRACES': 'true',
        if (options.allowNetwork) 'HOTTEST_ALLOW_NETWORK': 'true',
        // The flutter script sets it, and flutter_tester inherits it there.
        if (sdk.flutterRoot != null) 'FLUTTER_ROOT': sdk.flutterRoot!,
        ...?testConfigEnvironment,
        'APP_NAME': packageName(),
        'UNIT_TEST_ASSETS': testAssetsDirectory,
        if (files != null) 'HOTTEST_FILES': files.join('\n'),
        if (!locate) 'HOTTEST_LOCATE': 'false',
        if (defaultBinding) 'HOTTEST_DEFAULT_BINDING': 'true',
        if (options.isolatePerFile) 'HOTTEST_ISOLATION': options.isolation.name,
        if (options.tags.isNotEmpty) 'HOTTEST_TAGS': jsonEncode(options.tags),
        if (options.excludeTags.isNotEmpty) 'HOTTEST_EXCLUDE_TAGS': jsonEncode(options.excludeTags),
      },
    );
    return Worker._(id, process);
  }

  final WorkerId id;
  final Process _process;
  final _ready = Completer<Declared>();
  Completer<Declared>? _redeclared;

  /// Results of the tests sent to the worker, in the order it runs them.
  final Queue<Completer<TestResult>> _pending = Queue();
  final _bye = Completer<void>();
  Completer<void>? _engineClosed;

  /// Closes the worker's current file engine or isolate so its tearDownAll
  /// runs and releases any resources before another engine starts.
  ///
  /// Returns `true` when closed cleanly, or `false` if closing timed out (in
  /// which case the worker process is killed and awaited).
  Future<bool> closeEngine({Duration timeout = const Duration(seconds: 60)}) async {
    if (_exited) {
      return false;
    }
    final closed = _engineClosed = Completer<void>();
    _process.stdin.writeln('CLOSE_ENGINE');
    var timedOut = false;
    await closed.future.timeout(
      timeout,
      onTimeout: () async {
        timedOut = true;
        _engineClosed = null;
        await kill();
      },
    );
    return !timedOut;
  }

  final _log = StringBuffer();
  final _vmServiceUri = Completer<Uri>();
  vm.VmService? _service;
  Future<CpuProfiler>? _profiler;
  bool _exited = false;

  Future<Declared> get ready => _ready.future;

  bool _isReady = false;

  /// Declared its tests, so it can run them.
  bool get isReady => _isReady;

  bool get isIdle => _pending.isEmpty && !_exited;

  /// The type of the test binding the worker has, null without one or
  /// outside Flutter. One that started without a binding gets one when a
  /// file it declares or a test installs it.
  String? binding;

  /// Whether a file installed [binding] while the worker declared it, before
  /// any of its tests ran.
  bool bindingWhileDeclaring = false;

  /// True when `flutter_tester` lacked `Spawn` and the worker fell back from
  /// file isolation to shared isolates.
  bool spawnFallback = false;

  bool get hasExited => _exited;

  String get log => _log.toString();

  void _onLine(String line) {
    final start = line.indexOf(protocolPrefix);
    if (start < 0) {
      const marker = 'The Dart VM service is listening on ';
      final at = line.indexOf(marker);
      if (at >= 0 && !_vmServiceUri.isCompleted) {
        final http = Uri.parse(line.substring(at + marker.length).trim());
        _vmServiceUri.complete(http.replace(scheme: 'ws', path: '${http.path}ws'));
      }
      if (_log.length < 200000) {
        _log.writeln(line);
      }
      return;
    }
    final message = line.substring(start + protocolPrefix.length);
    final space = message.indexOf(' ');
    final type = message.substring(0, space);
    final dynamic payload;
    try {
      payload = jsonDecode(message.substring(space + 1));
    } on FormatException {
      // The worker was stopped while it wrote the line, like a worker that
      // still declared its tests when the others had run them all.
      _log.writeln('Cut off: ${line.length > 200 ? line.substring(0, 200) : line}');
      return;
    }
    switch (type) {
      case 'READY':
        final map = payload as Map;
        final declarations = [
          for (final test in (map['tests'] as List).cast<Map>())
            (
              name: test['name'] as String,
              url: test['url'] as String?,
              line: test['line'] as int?,
              column: test['column'] as int?,
              timeoutMs: test['timeoutMs'] as int?,
            ),
        ];
        final declared = (
          tests: declarations,
          otherBinding: (map['otherBinding'] as List).cast<String>(),
          undeclarable: ((map['undeclarable'] as Map?) ?? const {}).cast<String, String>(),
          binding: map['binding'] as String?,
          widgetFree: ((map['widgetFree'] as List?) ?? const []).cast<String>(),
        );
        final redeclared = _redeclared;
        if (redeclared != null) {
          _redeclared = null;
          redeclared.complete(declared);
        } else if (!_ready.isCompleted && hotReloads.isNotEmpty && !_reloading) {
          _reloading = true;
          unawaited(_catchUp(List.of(hotReloads)));
        } else if (!_ready.isCompleted) {
          _isReady = true;
          binding = declared.binding;
          spawnFallback = map['spawnFallback'] == true;
          _ready.complete(declared);
          if (profileDirectory != null) {
            _profiler = _connect().then((service) async => CpuProfiler.start(service, await _isolateId()));
          }
        }
      case 'RESULT':
        final map = payload as Map;
        if (map.containsKey('binding')) {
          binding = map['binding'] as String?;
          bindingWhileDeclaring = map['bindingWhileDeclaring'] == true;
        }
        if (_pending.isEmpty) {
          break;
        }
        _pending.removeFirst().complete(
          TestResult(
            map['ms'] as int,
            (map['errors'] as List).cast<String>(),
            map['output'] as String?,
            skipped: map['skipped'] == true,
            ranAlone: map['ranAlone'] == true,
            ranInOrder: map['ranInOrder'] == true,
            infraFailure: map['infraFailure'] == true,
            setUpAllMs: map['setUpAllMs'] as int? ?? 0,
            tearsDown: map['tearsDown'] == true,
            cpuMs: map['cpuMs'] as int?,
            processCpuMs: map['processCpuMs'] as int?,
            worker: id,
            at: map['at'] as int?,
            seq: resultSeq++,
          ),
        );
      case 'ENGINE_CLOSED':
        _engineClosed?.complete();
        _engineClosed = null;
      case 'BYE':
        if (!_bye.isCompleted) {
          _bye.complete();
        }
    }
  }

  /// Sends [indices] at once, which the worker runs one after another, so
  /// tiny tests do not wait for a round trip each.
  ///
  /// [addresses] name each test by its file and position there instead of
  /// its index in the worker, see `WorkerPool._address`.
  List<Future<TestResult>> runBatch(List<int> indices, {List<String>? addresses}) {
    _log.clear();
    final completers = [for (final _ in indices) Completer<TestResult>()];
    _pending.addAll(completers);
    _process.stdin.write((addresses ?? indices).map((it) => 'RUN $it\n').join());
    return [for (final completer in completers) completer.future];
  }

  Future<vm.VmService> _connect() async {
    final uri = await _vmServiceUri.future;
    return _service ??= await vm_io.vmServiceConnectUri(uri.toString());
  }

  Future<String> _isolateId() async {
    final isolates = (await (await _connect()).getVM()).isolates!;
    return isolates.first.id!;
  }

  Future<StaticFieldIndex> indexStaticFields(LibraryScope scope) async {
    final service = await _connect();
    return await StaticFieldIndex.build(service, await _isolateId(), scope: scope);
  }

  Future<StaticStateSnapshot> captureStaticState(StaticFieldIndex index) async {
    final service = await _connect();
    return await StaticStateSnapshot.read(service, await _isolateId(), index);
  }

  Future<bool> reload(String delta) async {
    final service = await _connect();
    final isolates = (await service.getVM()).isolates ?? [];
    for (final isolate in isolates) {
      final report = await service.reloadSources(isolate.id!, rootLibUri: File(delta).absolute.uri.toString());
      if (report.success != true) {
        final notices = (report.json?['notices'] as List?)?.cast<Map>() ?? const [];
        final reasons = notices.map((it) => it['message'] ?? it['kind']).nonNulls;
        stdout.writeln('Hot reload rejected the change: ${reasons.isEmpty ? report.json : reasons.join(', ')}');
        return false;
      }
    }
    return true;
  }

  Future<vm.SourceReport> coverage(String package) async {
    final service = await _connect();
    return await service.getSourceReport(
      await _isolateId(),
      [vm.SourceReportKind.kCoverage],
      reportLines: true,
      forceCompile: true,
      libraryFilters: ['package:$package/'],
    );
  }

  /// Whether the worker reloads the changes of the watch session before it
  /// is ready, see [hotReloads].
  bool _reloading = false;

  /// Reloads [reloads] and declares the tests again, which then make it
  /// ready.
  Future<void> _catchUp(List<String> reloads) async {
    try {
      for (final delta in reloads) {
        if (!await reload(delta)) {
          throw StateError('worker $id could not reload $delta');
        }
      }
      _process.stdin.writeln('REDECLARE');
    } on Object catch (error, stack) {
      if (!_ready.isCompleted) {
        _ready.completeError(error, stack);
      }
    }
  }

  Future<Declared> redeclare() {
    final completer = _redeclared = Completer<Declared>();
    _process.stdin.writeln('REDECLARE');
    return completer.future;
  }

  /// Declares [files] too, and returns all tests the worker declared.
  Future<Declared> declare(Set<String> files) {
    final completer = _redeclared = Completer<Declared>();
    _process.stdin.writeln('DECLARE ${files.join('\t')}');
    return completer.future;
  }

  Future<void> _disposeService() async {
    final service = _service;
    _service = null;
    await service?.dispose();
  }

  Future<void> kill() async {
    if (!_exited) {
      _process.kill(ProcessSignal.sigkill);
    }
    await _process.exitCode;
    await _disposeService();
  }

  // A pool exits idle workers early and all of them again at the end, by
  // then the first EXIT may have closed the worker's stdin.
  Future<void>? _exiting;
  Future<void> exit() => _exiting ??= _exit();

  Future<void> _exit() async {
    if (_exited) {
      await _disposeService();
      return;
    }
    await (await _profiler)?.stop('$profileDirectory/worker_$id.json');
    _process.stdin.writeln('EXIT');
    await _bye.future.timeout(const Duration(seconds: 10), onTimeout: kill);
    await _disposeService();
    // Wait for the OS process to finish exiting so open file and cwd handles
    // are released before hottest returns (matters on Windows).
    await _process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () async {
        await kill();
        return -1;
      },
    );
  }
}

/// Identifies a [Worker] over the whole run, never reused.
///
/// Not the slot a worker runs in: a slot gets a new worker, with a new id,
/// when its worker stops.
extension type const WorkerId(int value) {}
