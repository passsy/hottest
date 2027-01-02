import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/cli/watch.dart';
import 'package:hottest/src/cpu_profile.dart';
import 'package:hottest/src/perfetto_trace.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/project/test_assets.dart';
import 'package:hottest/src/project/test_files.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/hook_result.dart';
import 'package:hottest/src/run/import_graph.dart';
import 'package:hottest/src/run/process_tree.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/timeouts.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:vm_service/vm_service.dart' as vm;
import 'package:vm_service/vm_service_io.dart' as vm_io;

const protocolPrefix = '\u0001HOTTEST ';

/// A worker process that exited while the tearDownAll of [file] ran, with
/// what the worker printed before.
typedef TearDownCrash = ({String file, int exitCode, String log});

/// The tearDownAll crashes of all workers not reported yet, see
/// `reportTearDownCrashes`.
final List<TearDownCrash> tearDownCrashes = [];

class Worker {
  Worker._(this.id, this._process, Set<String>? files, this._isolatePerTest, {bool customProfilePeriod = false})
    : _hasCustomProfilePeriod = customProfilePeriod {
    _running.add(this);
    if (_quitting) {
      // Started while killAll looked for the others.
      _process.kill(ProcessSignal.sigkill);
    }
    // A worker that exits on its own before its exit code arrives closes the
    // pipe under the next command, like EXIT at the end of a run. Its exit
    // code tells, the write error would crash hottest after all tests passed.
    _process.stdin.done.ignore();
    // A shard can exceed the OS limit for a single environment variable.
    // Send it before any commands, in the same UTF-8 stream the worker reads.
    _process.stdin.add(utf8.encode('FILES ${jsonEncode(files?.toList())}\n'));
    final stdoutDone = Completer<void>();
    _process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(_onLine, onDone: stdoutDone.complete, onError: (Object _) {});
    final stderrDone = Completer<void>();
    _process.stderr.transform(utf8.decoder).listen(_log.write, onDone: stderrDone.complete, onError: (Object _) {});
    _handled = _process.exitCode.then((code) async {
      _exited = true;
      _running.remove(this);
      // The lines it wrote last tell what it did when it exited, they may
      // arrive after its exit code.
      await Future.wait([
        stdoutDone.future,
        stderrDone.future,
      ]).timeout(const Duration(seconds: 2), onTimeout: () => []);
      if (!_quitting && wasInterrupted(code)) {
        // Ctrl+C in a terminal interrupts the worker and hottest, which may
        // notice the exit of the worker first.
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      if (_quitting) {
        // No crash to report or to replace, hottest ends.
        return;
      }
      // Exited in the tearDownAll of a file, after the results of its
      // tests: they stand. The tests still waiting never started.
      // A hook that timed out is already reported.
      final tearingDown = _killed || _hookTimedOut ? null : _tearingDown;
      final setup = _killed || _hook?.setup != true ? null : _hook;
      if (setup != null) {
        setup.errors.add('worker $id exited with $code during setUpAll');
        setup.duration += _hookWatch.elapsed;
        if (_pending.isNotEmpty) {
          _pending.removeFirst().complete(TestResult(0, const [], null, blockedBy: setup.name, infraFailure: true));
        }
      }
      if (tearingDown != null) {
        tearDownCrashes.add((file: tearingDown, exitCode: code, log: _log.toString()));
      }
      progress?.stopped(id);
      if (_tearingDown case final file?) {
        windows?.endFile(file);
      }
      if (_tearingDown ?? lastFile case final file? when _exiting == null && !_willRunAgain) {
        // What it read went with it.
        fileReads?.addUnknown(file);
      }
      _engineClosed?.complete();
      _engineClosed = null;
      if (!_ready.isCompleted) {
        _ready.completeError(StateError('worker $id exited with $code before ready:\n$_log'));
      }
      while (_pending.isNotEmpty) {
        _pending.removeFirst().complete(
          TestResult(
            0,
            [
              if (tearingDown != null)
                'worker $id exited with $code in the tearDownAll of $tearingDown before the test started'
              else
                'worker $id exited with $code',
            ],
            _log.toString(),
            infraFailure: true,
            notRun: tearingDown != null,
          ),
        );
      }
      if (!_bye.isCompleted) {
        _bye.complete();
      }
    });
  }

  /// Makes the workers of a watch session report what the tests read by path.
  static Map<String, String>? get _readEnvironment => switch (fileReads) {
    final reads? => {'HOTTEST_READ_ROOTS': jsonEncode(reads.roots)},
    null => null,
  };

  /// Empty lists clear the tags inherited when a test runs hottest itself.
  static Map<String, String> _tagEnvironment(Options options) {
    return {'HOTTEST_TAGS': jsonEncode(options.tags), 'HOTTEST_EXCLUDE_TAGS': jsonEncode(options.excludeTags)};
  }

  static Future<Worker> start(
    WorkerId id,
    Sdk sdk,
    File dill,
    Options options,
    Set<String>? files, {
    bool locate = false,
  }) async {
    final customProfilePeriod = options.dartFlags?.contains(RegExp('profile[-_]period')) ?? false;
    if (!sdk.isFlutter) {
      final process = await Process.start(
        sdk.dart,
        [
          '--enable-vm-service=0',
          '--disable-service-auth-codes',
          '--no-dds',
          '--enable-asserts',
          if (profileDirectory != null) ...[
            '--profiler',
            '--pause-isolates-on-exit',
            if (!customProfilePeriod) '--profile-period=$profilePeriod',
          ],
          ...?options.dartFlags?.split(' ').where((it) => it.isNotEmpty),
          '--packages=$packageConfigPath',
          dill.path,
        ],
        environment: {
          ...?testConfigEnvironment,
          if (!locate) 'HOTTEST_LOCATE': 'false',
          if (options.allowNetwork) 'HOTTEST_ALLOW_NETWORK': 'true',
          'HOTTEST_ISOLATION': options.isolation.name,
          ...?_readEnvironment,
          ..._tagEnvironment(options),
        },
      );
      return Worker._(id, process, files, options.isolatePerTest, customProfilePeriod: customProfilePeriod);
    }
    final flutterDartFlags = [
      if (profileDirectory != null && !customProfilePeriod) '--profile_period=$profilePeriod',
      if (options.dartFlags != null && options.dartFlags!.isNotEmpty) options.dartFlags!,
    ].join(',');
    final process = await Process.start(
      sdk.tester,
      [
        // Hot reload and coverage need it, and it costs no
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
        if (flutterDartFlags.isNotEmpty) '--dart-flags=$flutterDartFlags',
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
        if (!locate) 'HOTTEST_LOCATE': 'false',
        'HOTTEST_ISOLATION': options.isolation.name,
        ...?_readEnvironment,
        if (options.isolateFonts) 'HOTTEST_ISOLATE_FONTS': 'true',
        ..._tagEnvironment(options),
      },
    );
    return Worker._(id, process, files, options.isolatePerTest, customProfilePeriod: customProfilePeriod);
  }

  final WorkerId id;
  final bool _isolatePerTest;
  final Process _process;

  int? get samplingPid => hasExited ? null : _vmPid ?? (Platform.isWindows ? null : _process.pid);
  int? _vmPid;
  final bool _hasCustomProfilePeriod;
  final _ready = Completer<Declared>();
  Completer<Declared>? _redeclared;

  /// Results of the tests sent to the worker, in the order it runs them.
  final Queue<Completer<TestResult>> _pending = Queue();
  final _bye = Completer<void>();
  Completer<void>? _engineClosed;

  /// The file whose engine closes, and its tearDownAll runs, from
  /// `TEARING_DOWN` until `TORN_DOWN`.
  String? _tearingDown;

  /// The file whose tearDownAll runs, null when none does.
  String? get tearingDown => _tearingDown;

  /// Completes once its exit is handled.
  late final Future<void> _handled;

  /// Killed by hottest, as it hung or its run was cancelled, which is no crash.
  /// Its process can take a moment to exit, and still send a result.
  bool get isKilled => _killed;
  bool _killed = false;

  /// Shared across workers for one run. Diagnostic rechecks stay separate.
  HookResults hooks = HookResults();

  /// Records each invocation separately on the timeline.
  void Function(HookResult hook, Duration elapsed, bool failed)? onHook;
  HookResult? _hook;
  HookResult? _recheckFailure;

  /// Its hook ran out of time. The worker waits for a `HOOK_ACK` it never
  /// gets, and only lives on until its coverage is collected.
  bool _hookTimedOut = false;

  void _endHook() {
    _hook = null;
    _hookLimit = null;
    progress?.stopped(id);
    _phaseChanged?.call();
  }

  Duration? _hookLimit;
  final _hookWatch = Stopwatch();
  void Function()? _phaseChanged;
  Progress? progress;

  /// A test, a group hook and closing an engine each have their own budget.
  /// A hook can start while waiting for either a RESULT or an engine to exit.
  Future<T> waitForPhase<T>(
    Future<T> result,
    Duration? limit,
    FutureOr<T> Function(Duration) onTimeout, {
    void Function()? resume,
  }) async {
    final done = Completer<T>();
    unawaited(
      result.then(
        (value) {
          if (!done.isCompleted) {
            done.complete(value);
          }
        },
        onError: (Object error, StackTrace stack) {
          if (!done.isCompleted) {
            done.completeError(error, stack);
          }
        },
      ),
    );
    Timer? timer;
    void restart() {
      timer?.cancel();
      final hook = _hook;
      if (hook != null) {
        if (isRechecking) {
          progress?.busy(id, hook.file, hook.name);
        } else {
          progress?.started(id, hook.file, hook.name, expected: Duration.zero);
        }
      } else {
        resume?.call();
      }
      final budget = hook != null ? _hookLimit : limit;
      if (budget != null) {
        timer = Timer(budget, () {
          if (!done.isCompleted) {
            done.complete(Future.sync(() => onTimeout(budget)));
          }
        });
      }
    }

    _phaseChanged = restart;
    restart();
    try {
      return await done.future;
    } finally {
      timer?.cancel();
      _phaseChanged = null;
    }
  }

  /// A timeout during setup blocks the pending test. During teardown it
  /// belongs to the previous group and the pending test still needs to run.
  ///
  /// The worker runs nothing after it and has to be killed.
  HookResult? recordHookTimeout() {
    if (_killed || _quitting || _exited) {
      return null;
    }
    final hook = _hook;
    if (hook != null) {
      hook.duration += _hookWatch.elapsed;
      if (!isRechecking) {
        onHook?.call(hook, _hookWatch.elapsed, true);
      }
      hook.errors.add(hook.setup ? 'setUpAll timed out' : 'tearDownAll timed out');
      _hookTimedOut = true;
      _hook = null;
      _hookLimit = null;
      return hook;
    }
    final file = _tearingDown;
    if (file == null || isRechecking) {
      return null;
    }
    _hookTimedOut = true;
    return hooks.get(file, '(tearDownAll)', setup: false)..errors.add('tearDownAll timed out');
  }

  /// Closes the worker's current file engine or isolate so its tearDownAll
  /// runs and releases any resources before another engine starts.
  ///
  /// Returns `true` when closed cleanly, or `false` if closing timed out (in
  /// which case [beforeKill] runs, then the worker process is killed and
  /// awaited).
  Future<bool> closeEngine({
    Duration timeout = const Duration(seconds: 60),
    Future<void> Function()? beforeKill,
  }) async {
    if (_exited) {
      return false;
    }
    final closed = _engineClosed = Completer<void>();
    _process.stdin.writeln('CLOSE_ENGINE');
    var timedOut = false;
    await waitForPhase(closed.future, timeout, (_) async {
      timedOut = true;
      _engineClosed = null;
      recordHookTimeout();
      await beforeKill?.call();
      await kill();
    });
    lastFile = null;
    return !timedOut;
  }

  final _log = StringBuffer();
  final _vmServiceUri = Completer<Uri>();
  vm.VmService? _service;
  Future<vm.VmService>? _connecting;
  Future<CpuProfiler?>? _profiler;
  final List<PerfettoSlice> _slices = [];
  ({String file, int startNs, int spawnEndNs, List<PerfettoSlice> children})? _openFileSlice;
  PerfettoWorkerTrace? _perfettoTrace;
  bool _exited = false;
  bool _disposed = false;

  /// CPU samples and timeline slices collected for this worker when
  /// `HOTTEST_PROFILE` is set, available after [exit] completes.
  PerfettoWorkerTrace? get perfettoTrace => _perfettoTrace;

  final HookLocations hookLocations = {};

  Future<Declared> get ready => _ready.future;

  bool _isReady = false;

  /// Declared its tests, so it can run them.
  bool get isReady => _isReady;

  bool get isIdle => _pending.isEmpty && !_exited && !_killed && !_hookTimedOut;

  /// Runs a test, or a tearDownAll.
  bool get isBusy => !_exited && !_killed && (_pending.isNotEmpty || isClosingEngine);

  /// Was told to close its engine, though its tearDownAll may not run yet.
  bool get isClosingEngine => _engineClosed != null;

  bool get hasExited => _exited;

  /// The last coverage snapshot, for when the worker crashes before its
  /// coverage is collected. Kept with the worker, which can move to another
  /// pool, see `WorkerPool._snapshotCoverage`.
  vm.SourceReport? coverageSnapshot;

  /// The coverage snapshot underway.
  Future<void>? snapshotting;

  /// The test files and `flutter_test_config.dart` files that loaded custom
  /// fonts into this Flutter worker's process-global `FontCollection`, from
  /// declaring files to their tearDownAll. Only known with `--isolate-fonts`,
  /// see `send` in worker.dart. Because `FontCollection`
  /// cannot be cleared across `Spawn()`ed engines (flutter/flutter#78997,
  /// flutter/flutter#186925, passsy/hottest#39), `--isolate-fonts` recycles
  /// this worker before the next isolated unit (next test under
  /// `--isolation=test`, next file under `--isolation=file`) that would not
  /// load the same fonts, see `WorkerPool._hasOtherFonts`.
  final Set<String> fontSources = {};

  /// Whether it loaded [fontSources] before a hot reload. The change can be in
  /// any library that loads fonts, also one a `flutter_test_config.dart` calls.
  bool hasFontsOfOldCode = false;

  /// Whether it runs a failed test again, alone. A tearDownAll can throw then
  /// just because the other tests of the file did not run.
  bool isRechecking = false;

  /// Flutter engines this process spawned for tests. Their native memory is
  /// only freed when it exits, also across the reruns of `--watch`.
  int enginesSpawned = 0;

  /// Memory measured after this worker's first engine, so tight memory does
  /// not thrash-recycle a worker before it has grown past its fresh footprint.
  int? baselineBytes;

  /// The file of the last test sent to this worker.
  String? lastFile;

  /// Where to note when a tearDownAll runs, which can be while the next file
  /// waits for this worker.
  FileRunWindows? windows;

  String get log => _log.toString();

  void _onLine(String line) {
    final start = line.indexOf(protocolPrefix);
    if (start < 0) {
      const marker = 'The Dart VM service is listening on ';
      final at = line.indexOf(marker);
      if (at >= 0 && !_vmServiceUri.isCompleted) {
        final http = Uri.parse(line.substring(at + marker.length).trim());
        _vmServiceUri.complete(http.replace(scheme: 'ws', path: '${http.path}ws'));
        if (profileDirectory != null) {
          _profiler = _startProfiler();
        }
      }
      if (_log.length < 200000) {
        _log.writeln(line);
      }
      return;
    }
    final message = line.substring(start + protocolPrefix.length);
    final space = message.indexOf(' ');
    if (space < 0) {
      _log.writeln('Cut off: $line');
      return;
    }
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
    if (payload case {'fontSources': final List<dynamic> sources}) {
      fontSources.addAll(sources.cast<String>());
    }
    if (payload case {'reads': final List<dynamic> reads}) {
      reads.cast<Map<String, dynamic>>().forEach((it) => fileReads?.add(it));
    }
    if (_hookTimedOut) {
      // The hook ended late, its timeout is already reported.
      return;
    }
    switch (type) {
      case 'READY':
        final map = payload as Map;
        _vmPid = map['pid'] as int?;
        final ranges = SetupRanges();
        for (final hook in ((map['hooks'] as List?) ?? const []).cast<Map<String, dynamic>>()) {
          final key = (hook['file'] as String, hook['name'] as String);
          if (hook['first'] != null) {
            ranges[key] = (first: hook['first'] as int, end: hook['end'] as int);
            continue;
          }
          hookLocations[key] = (
            url: hook['url'] as String?,
            line: hook['line'] as int?,
            column: hook['column'] as int?,
          );
        }
        final declarations = [
          for (final test in (map['tests'] as List).cast<Map>())
            (
              file: test['file'] as String,
              name: test['name'] as String,
              url: test['url'] as String?,
              line: test['line'] as int?,
              column: test['column'] as int?,
              timeoutMs: test['timeoutMs'] as int?,
            ),
        ];
        final declared = (
          tests: declarations,
          setupRanges: ranges,
          setUps: {
            for (final MapEntry(:key, :value) in ((map['setUps'] as Map?) ?? const {}).entries)
              key as String: [for (final positions in value as List) (positions as List).cast<int>().toSet()],
          },
          tearingDown: {...((map['tearsDown'] as List?) ?? const []).cast<String>()},
          undeclarable: ((map['undeclarable'] as Map?) ?? const {}).cast<String, String>(),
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
          _ready.complete(declared);
        }
      case 'HOOK_START':
        final map = payload as Map;
        final file = map['file'] as String;
        final name = map['name'] as String;
        final setup = map['setup'] == true;
        _hook = isRechecking ? HookResult(file, name, setup: setup) : hooks.get(file, name, setup: setup);
        final timeout = map['timeoutMs'] as int?;
        _hookLimit = switch (timeout) {
          final int ms => Duration(milliseconds: ms),
          null when _isolatePerTest => null,
          null => rerunLimit(null),
        };
        _hookWatch
          ..reset()
          ..start();
        _phaseChanged?.call();
      case 'HOOK_DONE':
        if (!_exited && !_killed) {
          _process.stdin.writeln('HOOK_ACK');
        }
        final hook = _hook;
        if (hook == null) {
          break;
        }
        final map = payload as Map;
        final start = map['startUs'] as int;
        final end = map['endUs'] as int;
        final elapsed = Duration(microseconds: end - start);
        final errors = (map['errors'] as List).cast<String>();
        hook.duration += elapsed;
        hook.errors.addAll(errors);
        if (!isRechecking) {
          onHook?.call(hook, elapsed, errors.isNotEmpty);
        }
        final output = map['output'] as String?;
        if (output != null) {
          hook.output.write(output);
        }
        if (profileDirectory != null) {
          (_openFileSlice?.children ?? _slices).add(
            PerfettoSlice(name: hook.name, startNs: start * 1000, endNs: end * 1000),
          );
        }
        if (isRechecking && hook.setup && hook.failed) {
          _recheckFailure = hook;
        }
        _endHook();
      case 'RESULT':
        final map = payload as Map;
        // An engine can die without taking down its host process. The
        // missing HOOK_DONE must not leave the next test on this deadline.
        final interrupted = _hook;
        if (interrupted != null) {
          interrupted.duration += _hookWatch.elapsed;
          interrupted.errors.add('engine ended during ${interrupted.name}');
          if (interrupted.setup) {
            map['blockedBy'] = interrupted.name;
            if (isRechecking) {
              _recheckFailure = interrupted;
            }
          }
          _endHook();
        }
        final recheck = _recheckFailure;
        _recheckFailure = null;
        if (recheck != null) {
          map['errors'] = ['${recheck.name} failed on recheck', ...recheck.errors];
          map['recheckSetup'] = true;
          map['output'] = recheck.output.toString();
          map['ms'] = recheck.duration.inMilliseconds;
          map.remove('blockedBy');
        }
        if (profileDirectory != null && map['startUs'] is int && map['endUs'] is int) {
          final startNs = (map['startUs']! as int) * 1000;
          final endNs = (map['endUs']! as int) * 1000;
          final testSlice = PerfettoSlice(name: (map['testName'] as String?) ?? 'test', startNs: startNs, endNs: endNs);
          final open = _openFileSlice;
          if (open != null) {
            open.children.add(testSlice);
          } else {
            _slices.add(testSlice);
          }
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
            recheckSetup: map['recheckSetup'] == true,
            blockedBy: map['blockedBy'] as String?,
            ranAlone: map['ranAlone'] == true,
            infraFailure: map['infraFailure'] == true,
            notRun: map['notRun'] == true,
            setUpAllMs: map['setUpAllMs'] as int? ?? 0,
            reported: map['reported'] == true,
            tearsDown: map['tearsDown'] == true,
            flutterSettings: {
              for (final MapEntry(:key, :value) in ((map['flutterSettings'] as Map?) ?? const {}).entries)
                key as String: (value as List).cast<String?>(),
            },
            cpuMs: map['cpuMs'] as int?,
            processCpuMs: map['processCpuMs'] as int?,
            worker: id,
            at: map['at'] as int?,
            seq: resultSeq++,
          ),
        );
      case 'SLICE':
        final map = payload as Map;
        if (map['startUs'] is int && map['endUs'] is int) {
          _slices.add(
            PerfettoSlice(
              name: map['name'] as String,
              startNs: (map['startUs']! as int) * 1000,
              endNs: (map['endUs']! as int) * 1000,
            ),
          );
        }
      case 'FILE_OPEN':
        final map = payload as Map;
        _closeOpenFileSlice();
        if (map['file'] is String && map['startUs'] is int && map['spawnEndUs'] is int) {
          final startNs = (map['startUs']! as int) * 1000;
          final spawnEndNs = (map['spawnEndUs']! as int) * 1000;
          _openFileSlice = (
            file: map['file']! as String,
            startNs: startNs,
            spawnEndNs: spawnEndNs,
            children: [PerfettoSlice(name: 'spawn & declare', startNs: startNs, endNs: spawnEndNs)],
          );
        }
      case 'FILE_CLOSE':
        final map = payload as Map;
        final closeStartNs = map['closeStartUs'] is int ? (map['closeStartUs']! as int) * 1000 : null;
        final closeEndNs = map['closeEndUs'] is int ? (map['closeEndUs']! as int) * 1000 : null;
        _closeOpenFileSlice(closeStartNs: closeStartNs, closeEndNs: closeEndNs);
      case 'TEARING_DOWN':
        final file = _tearingDown = (payload as Map)['file'] as String;
        windows?.startFile(file);
      case 'TORN_DOWN':
        if (_hook?.setup == false) {
          _endHook();
        }
        if (_tearingDown case final file?) {
          windows?.endFile(file);
        }
        _tearingDown = null;
      case 'DRAIN_ISOLATE':
        final isolateId = (payload as Map)['id'] as String;
        unawaited(_drainIsolateForWorker(isolateId));
      case 'ENGINE_CLOSED':
        _engineClosed?.complete();
        _engineClosed = null;
      case 'BYE':
        if (!_bye.isCompleted) {
          _bye.complete();
        }
    }
  }

  /// Sends the tests at [addresses] at once, which the worker runs one after
  /// another, so tiny tests do not wait for a round trip each.
  ///
  /// [addresses] name each test by its file and position there, see
  /// `WorkerPool._address`.
  List<Future<TestResult>> runBatch(List<String> addresses) {
    _log.clear();
    final completers = [for (final _ in addresses) Completer<TestResult>()];
    _pending.addAll(completers);
    _process.stdin.write(addresses.map((it) => 'RUN $it\n').join());
    return [for (final completer in completers) completer.future];
  }

  /// Skips the tests of [runBatch] that have not started. Their results say
  /// that they did not run.
  void cancelBatch() {
    if (!_exited && !_killed && _pending.isNotEmpty) {
      _process.stdin.writeln('CANCEL');
    }
  }

  Future<vm.VmService> _connect() => _connecting ??= _connectOnce();

  Future<vm.VmService> _connectOnce() async {
    final uri = await _vmServiceUri.future;
    final service = await vm_io.vmServiceConnectUri(uri.toString());
    if (_disposed) {
      await service.dispose();
      throw StateError('worker $id service already disposed');
    }
    return _service = service;
  }

  void _closeOpenFileSlice({int? closeStartNs, int? closeEndNs}) {
    final open = _openFileSlice;
    if (open == null) {
      return;
    }
    _openFileSlice = null;
    if (closeStartNs != null &&
        closeEndNs != null &&
        closeEndNs > closeStartNs &&
        (open.children.isEmpty || open.children.last.endNs <= closeStartNs)) {
      open.children.add(PerfettoSlice(name: 'close', startNs: closeStartNs, endNs: closeEndNs));
    }
    var endNs = closeEndNs ?? open.spawnEndNs;
    for (final child in open.children) {
      if (child.endNs > endNs) {
        endNs = child.endNs;
      }
    }
    _slices.add(PerfettoSlice(name: open.file, startNs: open.startNs, endNs: endNs, children: open.children));
  }

  void _attachSlices(CpuProfiler profiler) {
    _closeOpenFileSlice();
    for (final slice in _slices) {
      profiler.addSlice(slice);
    }
    _slices.clear();
  }

  Future<CpuProfiler?> _startProfiler() async {
    try {
      final service = await _connect();
      return await CpuProfiler.start(
        service,
        workerId: id.value,
        pid: _process.pid,
        setPeriod: !_hasCustomProfilePeriod,
      );
    } on Object catch (error, stack) {
      if (!_exited && !_disposed) {
        warn('CPU profiler failed to attach to worker $id: $error\n$stack');
      }
      return null;
    }
  }

  Future<void> _drainIsolateForWorker(String isolateId) async {
    try {
      final profiler = await _profiler;
      if (profiler != null && !profiler.isStopped) {
        await profiler.drainIsolate(isolateId);
      }
    } finally {
      if (!_exited && !_disposed) {
        _process.stdin.writeln('DRAINED $isolateId');
      }
    }
  }

  Future<String> _isolateId() async {
    final isolates = (await (await _connect()).getVM()).isolates!;
    return isolates.first.id!;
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

  /// The test this worker ran last, for per-test coverage, see
  /// `HOTTEST_COVERAGE_PER_TEST`.
  String? lastTest;

  /// Experiment: the coverage of each isolate group a Dart worker starts per
  /// file or test (`HOTTEST_NEW_GROUP`), taken while it pauses on exit.
  /// [onReport] gets the isolate's name, see `_spawnDartEngine`.
  Future<void> coverageOnExit(String package, void Function(String name, vm.SourceReport report) onReport) async {
    final service = await _connect();
    await service.setFlag('pause_isolates_on_exit', 'true');
    service.onDebugEvent.listen((event) async {
      final isolate = event.isolate;
      if (event.kind != vm.EventKind.kPauseExit || isolate?.id == null) {
        return;
      }
      try {
        final name = isolate!.name ?? '';
        if (name.startsWith('hottest-unit ')) {
          onReport(
            name.substring('hottest-unit '.length),
            await service.getSourceReport(
              isolate.id!,
              [vm.SourceReportKind.kCoverage],
              reportLines: true,
              forceCompile: true,
              libraryFilters: ['package:$package/'],
            ),
          );
        }
      } on Object catch (error) {
        stderr.writeln('per-test coverage of ${isolate!.name} failed: $error');
      } finally {
        try {
          await service.resume(isolate!.id!);
        } on Object {
          // Gone meanwhile.
        }
      }
    });
    try {
      await service.streamListen(vm.EventStreams.kDebug);
    } on vm.RPCError {
      // Already listened.
    }
  }

  /// Updates [graph] to the program as it runs now, after [changed] did.
  Future<void> updateGraph(ImportGraph graph, {required Set<String> changed, required PackageConfig packages}) async =>
      await graph.update(await _connect(), changed: changed, packages: packages);

  /// Line coverage of the libraries of [package] so far.
  ///
  /// Without [forceCompile] it is cheaper but has no misses for functions
  /// that never ran, see [WorkerPool] for the snapshots that use it.
  Future<vm.SourceReport> coverage(String package, {bool forceCompile = true}) async {
    final service = await _connect();
    return await service.getSourceReport(
      await _isolateId(),
      [vm.SourceReportKind.kCoverage],
      reportLines: true,
      forceCompile: forceCompile,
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
    _disposed = true;
    final service = _service;
    _service = null;
    _connecting = null;
    await service?.dispose();
  }

  /// The workers whose process runs, of all pools.
  static final _running = <Worker>{};

  /// Since [killAll], a worker that exits is not reported or replaced.
  static bool _quitting = false;

  /// Kills all workers and what their tests started, before hottest ends in
  /// the middle of a run. A blocked worker would not notice that it is gone.
  ///
  /// Ctrl+C in a terminal interrupts the workers too. When one exits before
  /// this looks, what its tests started and ignores the interrupt runs on.
  static Future<void> killAll() {
    _quitting = true;
    return killTrees([for (final worker in _running) worker._process]);
  }

  /// Kills the worker and what its tests started. Completes once it is gone.
  ///
  /// When its file [willRunAgain] anyway, that tells what it reads.
  Future<void> kill({bool willRunAgain = false}) {
    if (!_exited) {
      _willRunAgain |= willRunAgain;
    }
    return _killing ??= _kill();
  }

  bool _willRunAgain = false;
  Future<void>? _killing;

  Future<void> _kill() async {
    _disposed = true;
    if (!_exited) {
      _killed = true;
      await killTrees([_process]);
    }
    // Not only its exit, what follows would count for the next run.
    await _handled;
    await _disposeService();
    await (await _profiler)?.close();
  }

  // A pool exits idle workers early and all of them again at the end, by
  // then the first EXIT may have closed the worker's stdin.
  Future<void>? _exiting;
  Future<void> exit() => _exiting ??= _exit();

  Future<void> _exit() async {
    final profiler = await _profiler;
    if (_exited) {
      if (profiler != null && (profiler.total > 0 || _slices.isNotEmpty || _openFileSlice != null)) {
        _attachSlices(profiler);
        await profiler.stop('$profileDirectory/worker_$id.json', drainLive: false);
        _perfettoTrace = profiler.workerTrace;
      }
      await profiler?.close();
      await _disposeService();
      return;
    }
    if (profiler != null) {
      _attachSlices(profiler);
      await profiler.stop('$profileDirectory/worker_$id.json');
      _perfettoTrace = profiler.workerTrace;
    }
    _process.stdin.writeln('EXIT');
    await waitForPhase(_bye.future, const Duration(seconds: 10), (_) {
      recordHookTimeout();
      return kill();
    });
    await profiler?.close();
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
