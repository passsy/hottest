// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:boolean_selector/boolean_selector.dart';
import 'package:test_api/scaffolding.dart' show Timeout;
// The src imports work on test_api versions whose backend.dart does not
// export Declarer, Group and Test yet.
import 'package:test_api/src/backend/declarer.dart';
import 'package:test_api/src/backend/group.dart';
import 'package:test_api/src/backend/metadata.dart';
import 'package:test_api/src/backend/operating_system.dart';
import 'package:test_api/src/backend/platform_selector.dart';
import 'package:test_api/src/backend/runtime.dart';
import 'package:test_api/src/backend/state.dart';
import 'package:test_api/src/backend/suite.dart';
import 'package:test_api/src/backend/suite_platform.dart';
import 'package:test_api/src/backend/test.dart';

// Copied next to this file into the project, which has no hottest package.
// ignore: always_use_package_imports
import 'hybrid.dart';
// ignore: always_use_package_imports
import 'reads.dart';

/// Prefix of every protocol line on stdout, so engine and app output can't
/// be confused with it.
const String protocolPrefix = '\u0001HOTTEST ';

/// Runs inside a `flutter_tester` or `dart` process, started by
/// `bin/hottest.dart`.
///
/// Declares all tests once, then runs the test indices the coordinator sends
/// on stdin, one at a time, in this warm process:
///
/// - stdin: `FILES <json>` before declaration, then `RUN <index>`, `CLOSE_ENGINE`, `REDECLARE` (after a hot reload)
///   or `EXIT`. `CANCEL` skips each `RUN` before it that has not started, with a `RESULT` that says `notRun`
///   and `HOOK_ACK` answers each `HOOK_DONE`, without it the worker runs nothing further
/// - stdout: `READY <json>` with name and declaration of each test and the
///   files whose main threw, `HOOK_START` and `HOOK_DONE` around group hooks,
///   and `RESULT <json>` for each requested test
///
/// Output a test prints is captured and only reported when the test fails.
/// The network of the worker, first thing in the entry's main, before a
/// test binding mocks HTTP.
void startNetwork() {
  // The binding replaces it with its own mock once a file installs it.
  if (!_allowNetwork) {
    HttpOverrides.global = _NoNetwork();
  }
  // flutter test's bootstrap connects to the tool with a WebSocket before
  // the test's main, which creates dart:io's one HttpClient of every
  // WebSocket.connect without a custom client. So a test's WebSocket reaches
  // the network there also with the binding's mock, which answers HTTP with
  // 400. A connect to a closed loopback port creates it the same way here,
  // with hottest's own network rule.
  WebSocket.connect('ws://127.0.0.1:1').ignore();
}

Future<void> runWorker(
  Future<void> Function() testMain,
  Future<void> Function(Future<void> Function() testMain) testExecutable,
) => _runInZone(() => _runWorker(testMain, testExecutable));

Future<void> _runInZone(Future<void> Function() body) {
  // The binding reports a failure after the test completed, outside the
  // test's zone. Unhandled, that error would kill the flutter_tester process.
  final done = Completer<void>();
  // A main that awaits the engine before it declares, like decoding an
  // image, leaves the event loop without Dart work, and flutter_tester
  // would exit. flutter test's channel to the runner keeps it open.
  final keepAlive = RawReceivePort();
  unawaited(done.future.whenComplete(keepAlive.close));
  runZonedGuarded(
    () => body().then(
      done.complete,
      onError: (Object error, StackTrace stack) {
        stderr.writeln('Worker failed: $error\n$stack');
        if (!done.isCompleted) {
          done.completeError(error, stack);
        }
      },
    ),
    (error, stack) {
      final errors = _currentErrors;
      if (errors != null) {
        errors.add('$error\n$stack');
      } else {
        stderr.writeln('Uncaught outside a test: $error\n$stack');
      }
    },
  );
  return done.future;
}

/// Tests for other platforms, like `@TestOn('browser')`, are left out like
/// `flutter test` does.
final _platform = SuitePlatform(Runtime.vm, os: OperatingSystem.findByIoName(Platform.operatingSystem));

/// `HOTTEST_PROFILE` keeps the output of passing tests too.
final bool _profiling = Platform.environment.containsKey('HOTTEST_PROFILE');

/// Errors of the test that runs right now.
List<String>? _currentErrors;

/// Files to declare on the next pass. Null selects all files and an empty
/// set starts a worker that declares files on demand.
Set<String>? _declaring;

/// The files whose main threw while this isolate declared them, with the
/// error, like one that installs another test binding than the one an
/// earlier file installed. The worker's own isolate declares each of them
/// again alone in a fresh engine or isolate, where nothing another file
/// left behind can break it, see `declareInEngines`.
final Map<String, String> _notDeclared = {};

/// The files of [_notDeclared] that declared alone in a fresh engine or
/// isolate, with the tests it declared. Their tests always run in one.
final Map<String, List<Object?>> _engineTests = {};

/// The files whose main threw alone in a fresh engine or isolate too, with
/// the error. Like `flutter test`, the host reports each as a failed test.
final Map<String, String> _undeclarable = {};

/// No test reaches the network, also one without the Flutter binding,
/// whose mock answers every request with a 400. Unlike `dart test`, on
/// purpose: a test that needs a server starts one on the loopback, which
/// stays reachable.
///
/// `--allow-network` lifts it, and a test can lift it for itself with
/// `HttpOverrides.runWithHttpOverrides(body, MyHttp())`, where `MyHttp`
/// extends [HttpOverrides] without overriding anything, which also gets past
/// the Flutter binding's mock in `flutter test`.
class _NoNetwork extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..connectionFactory = (uri, proxyHost, proxyPort) {
        final host = proxyHost ?? uri.host;
        final isLoopback = host == 'localhost' || (InternetAddress.tryParse(host)?.isLoopback ?? false);
        if (!isLoopback) {
          return Future.error(SocketException('hottest blocks network access in tests: $uri'));
        }
        final port = proxyPort ?? uri.port;
        if (uri.isScheme('https') && proxyHost == null) {
          return SecureSocket.startConnect(host, port, context: context);
        }
        return Socket.startConnect(host, port);
      };
  }
}

/// dart:ui's IsolateNameServer, which this file can't import, set by the
/// entry of a Flutter project. A spawned engine finds the port of its worker
/// through it.
void Function(String name, SendPort port)? registerPort;
SendPort? Function(String name)? lookupPort;

/// Flutter's settings that a test can change and leave to the next one, by
/// name, set by the entry of a Flutter project in each engine. Empty
/// without a test binding.
Map<String, String> Function()? flutterSettings;

/// Registers a callback invoked when `loadFontFromList` / `FontLoader.load`
/// loaded fonts into this isolate's process. Returns whether it is registered.
/// Set by the entry of a Flutter project.
bool Function(void Function() onFontsLoaded)? watchSystemFonts;

/// The `flutter_test_config.dart` and test files that loaded fonts, in the
/// worker's own isolate also those its engines reported. The fonts stay in its
/// process, and the engine of each file loads those of its config again.
final _fontSources = <String>{};

/// `--isolate-fonts`, without it nothing watches for fonts.
final bool _isolateFonts = Platform.environment['HOTTEST_ISOLATE_FONTS'] == 'true';

/// Whether this isolate notices fonts, and noticed any since [_fontSources]
/// was last updated.
bool _watchesFonts = false;
bool _fontsLoaded = false;

void _watchFonts() {
  if (_isolateFonts && !_watchesFonts) {
    _watchesFonts = watchSystemFonts?.call(() => _fontsLoaded = true) ?? false;
  }
}

/// Notes the files that tests read by their path, for `--watch`, which sets
/// the directories where changes count.
final ReadRecorder? _recorder = switch (Platform.environment['HOTTEST_READ_ROOTS']) {
  final roots? => ReadRecorder((jsonDecode(roots) as List).cast<String>()),
  null => null,
};

/// What test files and configs read, for the next message to the coordinator.
final _reads = <Map<Object?, Object?>>[];

/// The test file that [declareFile] declares.
String? _declaringFile;

void _recordReads() {
  // Not in place of overrides of a test, which hold for its whole process.
  if (_recorder != null && IOOverrides.current == null) {
    IOOverrides.global = _recorder;
  }
}

/// Everything read since the last note was read by [sources], while they
/// declared their tests or ran them.
void _noteReads(Iterable<String> sources, {required bool declaring}) {
  final recorder = _recorder;
  if (recorder == null) {
    return;
  }
  final (:reads, :isComplete) = recorder.take();
  final reusable = recorder.canReuse && IOOverrides.current == recorder;
  if (reads.isEmpty && isComplete && reusable) {
    return;
  }
  for (final source in sources) {
    _reads.add({
      ..._readsMessage(source, reads, isComplete: isComplete, declaring: declaring),
      if (!reusable) 'unsupported': true,
    });
  }
}

/// Unless it [isComplete], [source] read more than [reads].
void _addReads(String source, List<(ReadKind, String)> reads, {required bool isComplete, required bool declaring}) {
  _reads.add(_readsMessage(source, reads, isComplete: isComplete, declaring: declaring));
}

Map<Object?, Object?> _readsMessage(
  String source,
  List<(ReadKind, String)> reads, {
  required bool isComplete,
  required bool declaring,
}) => {
  'source': source,
  'declaring': declaring,
  'isComplete': isComplete,
  for (final kind in ReadKind.values)
    kind.name: [
      for (final (it, path) in reads)
        if (it == kind) path,
    ],
};

/// Moves what an engine attached to its message, the font sources and the
/// files it read, to that of this process.
void _takeNotes(Map<String, Object?> message) {
  if (message.remove('reads') case final List<Object?> reads) {
    _reads.addAll(reads.cast<Map<Object?, Object?>>());
  }
  if (message.remove('fontSources') case final List<Object?> sources) {
    _fontSources.addAll(sources.cast<String>());
  }
}

void _noteFonts(String source) {
  if (_fontsLoaded) {
    _fontsLoaded = false;
    _fontSources.add(source);
  }
}

/// The `flutter_test_config.dart` at [path] set up what it does and runs the
/// main of a file now.
void configSetUp(String path) {
  _noteFonts(path);
  _noteReads([path, if (_declaringFile case final file?) file], declaring: true);
}

/// [flutterSettings] when this engine ran its first test, before the setUpAll
/// of the file: what a fresh engine starts with.
Map<String, String>? _initialSettings;

/// The [flutterSettings] that differ from [_initialSettings], each with the
/// initial value and the current one, to tell why a test fails only in or
/// only out of order.
Map<String, List<String?>> _changedSettings() {
  final read = flutterSettings;
  if (read == null) {
    return const {};
  }
  final now = read();
  var initial = _initialSettings;
  // Without a binding before the first setUpAll, the first time there is one.
  if (initial == null || initial.isEmpty) {
    initial = _initialSettings = now;
  }
  return {
    for (final MapEntry(:key, :value) in now.entries)
      if (initial[key] != value) key: [initial[key], value],
  };
}

/// Isolation mode from `HOTTEST_ISOLATION`: `file` (default, a lightweight
/// Flutter engine or Dart isolate per file inside the warm worker), `test`
/// (`--isolation=test`, one per test, running the file's main and setUpAll
/// before each test). The spawned isolate joins the
/// worker's isolate group, so it shares the compiled code and a hot reload,
/// and starts with the statics and the binding of a fresh process.
final String _isolation = Platform.environment['HOTTEST_ISOLATION'] ?? 'file';
final bool _isolatePerTest = _isolation == 'test';

/// Working directory the worker started in, restored between test files and
/// before spawning a new engine or isolate so a test that changes
/// `Directory.current` cannot affect later files.
String? _initialDirectory;

void _resetDirectory() {
  _restoreDirectory();
  _recorder?.resetDirectory();
}

void _restoreDirectory() {
  final dir = _initialDirectory;
  if (dir == null) {
    return;
  }
  try {
    if (Directory.current.path == dir) {
      return;
    }
  } on FileSystemException {
    // The previous working directory was deleted.
  }
  Directory.current = dir;
}

typedef _SingleTest = ({int index, int position, String? expectedName});

/// Entrypoint helper for a spawned Flutter engine (`hottestEngineMain` in
/// `entry.dart`). Completes the handshake over `IsolateNameServer` without
/// touching `PlatformDispatcher.defaultRouteName` (which stays `/`).
Future<void> runFileEngine(
  Future<void> Function() testMain,
  Future<void> Function(Future<void> Function() testMain) testExecutable,
) async {
  final replies = lookupPort?.call(_enginePortName);
  if (replies == null) {
    stderr.writeln('hottestEngineMain: parent worker port not registered');
    Isolate.current.kill();
    return;
  }
  final commands = ReceivePort();
  replies.send(['PORT', commands.sendPort, Isolate.current.controlPort]);
  final iterator = StreamIterator<Object?>(commands);
  try {
    if (!await iterator.moveNext()) {
      commands.close();
      Isolate.current.kill();
      return;
    }
    final config = iterator.current! as List<Object?>;
    final file = config[0]! as String;
    final locate = config[1]! as bool;
    final reportDeclarations = config.length <= 2 || config[2]! as bool;
    final _SingleTest? singleTest = config.length > 5 && config[3] != null
        ? (index: config[3]! as int, position: config[4]! as int, expectedName: config[5] as String?)
        : null;
    await _runInZone(
      () => _runWorker(
        testMain,
        testExecutable,
        engineFile: file,
        engineLocate: locate,
        engineReportDeclarations: reportDeclarations,
        singleTest: singleTest,
        engineReplies: replies,
        engineCommands: commands,
        engineCommandIterator: iterator,
      ),
    );
  } on Object catch (error, stack) {
    replies.send(['ERROR', '$error\n$stack']);
    commands.close();
    Isolate.current.kill();
  }
}

typedef _DartEngineStart = ({
  String file,
  bool locate,
  bool reportDeclarations,
  _SingleTest? singleTest,
  SendPort replies,
  Future<void> Function() testMain,
  Future<void> Function(Future<void> Function() testMain) testExecutable,
});

/// Experiment: each file or test of a Dart package in a new isolate group
/// of its own, so its coverage counters start at zero, see
/// `HOTTEST_COVERAGE_PER_TEST`. The isolate's name tells hottest whose
/// coverage it is.
final bool _newGroupPerUnit = Platform.environment['HOTTEST_NEW_GROUP'] == 'true';

Future<Isolate> _spawnDartEngine(_DartEngineStart start, SendPort onExit) {
  if (!_newGroupPerUnit) {
    return Isolate.spawn<_DartEngineStart>(
      _startDartEngine,
      start,
      onExit: onExit,
      errorsAreFatal: false,
      debugName: start.file,
    );
  }
  final single = start.singleTest;
  // A new group runs the worker's own kernel again, whose main hands the
  // message to runDartEngine. Closures can't cross groups, so it sends data.
  return Isolate.spawnUri(
    Platform.script,
    const [],
    [
      start.file,
      start.locate,
      start.reportDeclarations,
      single?.index,
      single?.position,
      single?.expectedName,
      start.replies,
    ],
    packageConfig: Isolate.packageConfigSync,
    onExit: onExit,
    errorsAreFatal: false,
    debugName: 'hottest-unit ${jsonEncode([start.file, single?.expectedName])}',
  );
}

/// The main of an isolate group that [_spawnDartEngine] started.
void runDartEngine(
  Future<void> Function() testMain,
  Future<void> Function(Future<void> Function() testMain) testExecutable,
  Object? message,
) {
  final m = message! as List<Object?>;
  _startDartEngine((
    file: m[0]! as String,
    locate: m[1]! as bool,
    reportDeclarations: m[2]! as bool,
    singleTest: m[3] == null ? null : (index: m[3]! as int, position: m[4]! as int, expectedName: m[5] as String?),
    replies: m[6]! as SendPort,
    testMain: testMain,
    testExecutable: testExecutable,
  ));
}

void _startDartEngine(_DartEngineStart start) {
  // Pure Dart has no Flutter test binding that replaces HttpOverrides.global,
  // so avoid the loopback WebSocket.connect probe on every spawned isolate.
  if (!_allowNetwork) {
    HttpOverrides.global = _NoNetwork();
  }
  final ReceivePort? commands;
  if (start.singleTest == null) {
    final port = commands = ReceivePort();
    start.replies.send(['PORT', port.sendPort, Isolate.current.controlPort]);
  } else {
    commands = null;
  }
  unawaited(
    _runInZone(
      () => _runWorker(
        start.testMain,
        start.testExecutable,
        engineFile: start.file,
        engineLocate: start.locate,
        engineReportDeclarations: start.reportDeclarations,
        singleTest: start.singleTest,
        engineReplies: start.replies,
        engineCommands: commands,
      ),
    ).catchError((Object error, StackTrace stack) {
      start.replies.send(['ERROR', '$error\n$stack']);
      commands?.close();
      Isolate.current.kill();
    }),
  );
}

/// Fixed IsolateNameServer key used during a worker's engine handshake.
/// Each worker process spawns at most one engine at a time.
const _enginePortName = 'hottest-engine';

/// flutter_tester's `Spawn(entrypoint, route)`, which starts an engine that
/// runs [entrypoint] with [route] as its default route name.
final void Function(Pointer<Uint8> entrypoint, Pointer<Uint8> route) _spawnEngine = DynamicLibrary.process()
    .lookupFunction<Void Function(Pointer<Uint8>, Pointer<Uint8>), void Function(Pointer<Uint8>, Pointer<Uint8>)>(
      'Spawn',
    );

/// Allocates a null-terminated UTF-8 C string; caller must free with [_free].
Pointer<Uint8> _cString(String text) {
  final bytes = utf8.encode(text);
  final pointer = _malloc(bytes.length + 1).cast<Uint8>();
  pointer.asTypedList(bytes.length + 1)
    ..setAll(0, bytes)
    ..[bytes.length] = 0;
  return pointer;
}

final Pointer<Void> Function(int size) _malloc = DynamicLibrary.process()
    .lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>('malloc');

final void Function(Pointer<Void> pointer) _free = DynamicLibrary.process()
    .lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('free');

/// The worker process's original stdout, captured before user code can replace
/// `IOOverrides.global`.
Stdout? _hostStdout;

/// Completed by the `HOOK_ACK` of the coordinator, or when it is gone.
Completer<void>? _hookAck;
bool _coordinatorGone = false;

/// Tells the coordinator that a group hook starts or ended.
///
/// After `HOOK_DONE` it waits for `HOOK_ACK`. The coordinator never sends it
/// for a hook that timed out, so nothing else runs in this worker while its
/// coverage is collected.
Future<void> _writeHook(String type, Map<String, Object?> payload) async {
  final ack = type == 'HOOK_DONE' && !_coordinatorGone ? _hookAck = Completer<void>() : null;
  final output = _hostStdout ?? stdout;
  output.writeln('$protocolPrefix$type ${jsonEncode(payload)}');
  await output.flush();
  await ack?.future;
}

void _completeHookAck() {
  _hookAck?.complete();
  _hookAck = null;
}

/// The engine or isolate of one file, seen from the worker.
class _FileEngine {
  _FileEngine._(this.file, this._replies, this._iterator, this._commands, this._isolate, this._onExit, this._exited);

  /// Spawns the engine or isolate for [file] and waits until it declared the
  /// file, with where each test is declared when [locate].
  static Future<_FileEngine> spawn(
    String file,
    Future<void> Function() testMain,
    Future<void> Function(Future<void> Function() testMain) testExecutable, {
    bool locate = false,
    bool reportDeclarations = false,
  }) async {
    final replies = ReceivePort();
    Isolate? isolate;
    final onExit = ReceivePort();
    final exited = Completer<void>();
    // listen, not first: closing the port before the exit is no error.
    onExit.listen((_) {
      if (!exited.isCompleted) {
        exited.complete();
      }
    });
    final isFlutter = registerPort != null;
    if (isFlutter) {
      registerPort!(_enginePortName, replies.sendPort);
      final entryPtr = _cString('hottestEngineMain');
      final routePtr = _cString('/');
      try {
        _spawnEngine(entryPtr, routePtr);
      } finally {
        _free(entryPtr.cast());
        _free(routePtr.cast());
      }
    } else {
      isolate = await _spawnDartEngine((
        file: file,
        locate: locate,
        reportDeclarations: reportDeclarations,
        singleTest: null,
        replies: replies.sendPort,
        testMain: testMain,
        testExecutable: testExecutable,
      ), onExit.sendPort);
    }
    final iterator = StreamIterator(replies);
    try {
      final hasFirst = await Future.any<bool>([iterator.moveNext(), exited.future.then((_) => false)]).timeout(
        const Duration(seconds: 30),
        onTimeout: () => throw TimeoutException('spawning engine for $file timed out'),
      );
      if (!hasFirst) {
        throw StateError('the engine of $file ended before it started');
      }
      final first = iterator.current! as List<Object?>;
      final firstType = first[0]! as String;
      if (firstType == 'ERROR') {
        throw StateError('the engine of $file failed: ${first[1]}');
      }
      if (firstType != 'PORT') {
        throw StateError('the engine of $file sent $firstType, expected PORT');
      }
      final commands = first[1]! as SendPort;
      if (isolate == null && first.length > 2 && first[2] is SendPort) {
        isolate = Isolate(first[2]! as SendPort)..addOnExitListener(onExit.sendPort);
      }
      if (isFlutter) {
        // Tell the spawned Flutter engine which file to declare and run.
        commands.send([file, locate, reportDeclarations]);
      }
      final engine = _FileEngine._(file, replies, iterator, commands, isolate, onExit, exited);
      engine.declared = await engine._next('READY');
      return engine;
    } catch (_) {
      onExit.close();
      replies.close();
      isolate?.kill(priority: Isolate.immediate);
      rethrow;
    }
  }

  /// Fast path for per-test isolation: spawns an engine or isolate directly
  /// for a single test without a `READY` / `RUN` round-trip, returning both
  /// the test's `RESULT` and the engine handle for cleanup.
  static Future<({_FileEngine engine, Map<String, Object?> result})> runSingle(
    String file,
    Future<void> Function() testMain,
    Future<void> Function(Future<void> Function() testMain) testExecutable, {
    required _SingleTest singleTest,
  }) async {
    final replies = ReceivePort();
    Isolate? isolate;
    final onExit = ReceivePort();
    final exited = Completer<void>();
    onExit.listen((_) {
      if (!exited.isCompleted) {
        exited.complete();
      }
    });
    final isFlutter = registerPort != null;
    if (isFlutter) {
      registerPort!(_enginePortName, replies.sendPort);
      final entryPtr = _cString('hottestEngineMain');
      final routePtr = _cString('/');
      try {
        _spawnEngine(entryPtr, routePtr);
      } finally {
        _free(entryPtr.cast());
        _free(routePtr.cast());
      }
    } else {
      isolate = await _spawnDartEngine((
        file: file,
        locate: false,
        reportDeclarations: false,
        singleTest: singleTest,
        replies: replies.sendPort,
        testMain: testMain,
        testExecutable: testExecutable,
      ), onExit.sendPort);
    }
    final iterator = StreamIterator(replies);
    try {
      SendPort? commands;
      if (isFlutter) {
        final hasFirst = await Future.any<bool>([iterator.moveNext(), exited.future.then((_) => false)]).timeout(
          const Duration(seconds: 30),
          onTimeout: () => throw TimeoutException('spawning engine for $file timed out'),
        );
        if (!hasFirst) {
          throw StateError('the engine of $file ended before it started');
        }
        final first = iterator.current! as List<Object?>;
        final firstType = first[0]! as String;
        if (firstType == 'ERROR') {
          throw StateError('the engine of $file failed: ${first[1]}');
        }
        if (firstType != 'PORT') {
          throw StateError('the engine of $file sent $firstType, expected PORT');
        }
        commands = first[1]! as SendPort;
        if (isolate == null && first.length > 2 && first[2] is SendPort) {
          isolate = Isolate(first[2]! as SendPort)..addOnExitListener(onExit.sendPort);
        }
        commands.send([file, false, false, singleTest.index, singleTest.position, singleTest.expectedName]);
      }
      final engine = _FileEngine._(file, replies, iterator, commands, isolate, onExit, exited);
      final result = await engine._next('RESULT');
      engine._commands ??= result.remove('commands') as SendPort?;
      engine.positions.add(singleTest.position);
      return (engine: engine, result: result);
    } catch (_) {
      onExit.close();
      replies.close();
      if (!exited.isCompleted) {
        isolate?.kill(priority: Isolate.immediate);
      }
      rethrow;
    }
  }

  final String file;

  /// The READY of the engine: the tests it declared, or why it could not.
  Map<String, Object?> declared = const {};

  final ReceivePort _replies;
  final StreamIterator<Object?> _iterator;
  SendPort? _commands;
  final Isolate? _isolate;
  final ReceivePort _onExit;
  final Completer<void> _exited;

  Future<Map<String, Object?>> _next(String type) async {
    final message = await _nextOrExit(type);
    if (message == null) {
      throw StateError('the engine of $file ended');
    }
    return message;
  }

  Future<Map<String, Object?>?> _nextOrExit(String type) async {
    while (true) {
      final hasNext = await Future.any<bool>([_iterator.moveNext(), _exited.future.then((_) => false)]);
      if (!hasNext) {
        return null;
      }
      final message = _iterator.current! as List<Object?>;
      final got = message[0]! as String;
      if (got == 'HOOK_START' || got == 'HOOK_DONE') {
        final payload = (message[1]! as Map<Object?, Object?>).cast<String, Object?>();
        await _writeHook(got, payload);
        (message[2] as SendPort?)?.send(null);
        continue;
      }
      final payload = message[1];
      if (got == 'ERROR') {
        throw StateError('the engine of $file failed: $payload');
      }
      if (got != type) {
        throw StateError('the engine of $file sent $got, expected $type');
      }
      final result = (payload! as Map<Object?, Object?>).cast<String, Object?>();
      _takeNotes(result);
      return result;
    }
  }

  /// The positions in [file] of the tests this engine ran, in order.
  final List<int> positions = [];

  /// Runs the test at [position] of [file] and returns its RESULT.
  Future<Map<String, Object?>> run(int index, int position, {String? expectedName}) {
    positions.add(position);
    final suffix = expectedName == null ? '' : '\t${jsonEncode(expectedName)}';
    _commands!.send('RUN $index $position $file$suffix');
    return _next('RESULT');
  }

  /// Runs the file's tearDownAlls and ends the engine or isolate.
  Future<void> close({Future<void> Function(String isolateId)? drainIsolate}) async {
    Map<String, Object?>? bye;
    try {
      if (!_exited.isCompleted) {
        final commands = _commands;
        if (commands == null) {
          await _exited.future.timeout(const Duration(seconds: 5), onTimeout: () {});
        } else {
          commands.send('EXIT');
          try {
            bye = await _nextOrExit('BYE');
          } on Object {
            // A tearDownAll ended the engine.
            if (!_isolateFonts) {
              rethrow;
            }
          }
          final isolateId = bye?['isolateId'] as String?;
          if (isolateId != null && drainIsolate != null && !_exited.isCompleted) {
            await drainIsolate(isolateId);
          } else if (bye != null && isolateId == null) {
            // It ends itself between tasks, see _runWorker. Killing it from
            // here could end it with its microtasks still queued.
            await _exited.future.timeout(const Duration(seconds: 5), onTimeout: () {});
          }
        }
      }
      if (bye == null && _recorder != null) {
        // It ended without telling what it read.
        _addReads(file, const [], isComplete: false, declaring: false);
      }
      if (bye == null && _isolateFonts) {
        // It ended by itself and may have loaded fonts before.
        _fontSources.add(file);
      }
    } finally {
      _onExit.close();
      _replies.close();
      if (!_exited.isCompleted) {
        _isolate?.kill(priority: Isolate.immediate);
      }
    }
  }

  /// Finishes closing an engine that is already ending itself right after
  /// sending its single `RESULT` in per-test isolation.
  Future<void> finishAutoClose() async {
    try {
      if (!_exited.isCompleted) {
        await _exited.future.timeout(const Duration(seconds: 5), onTimeout: () {});
      }
    } finally {
      _onExit.close();
      _replies.close();
      if (!_exited.isCompleted) {
        _isolate?.kill(priority: Isolate.immediate);
      }
    }
  }
}

/// `--tags`, which a test's tags must all match, and `--exclude-tags`, of
/// which none may match, like `flutter test`. A test they leave out is not
/// run and not reported, not skipped.
final BooleanSelector _includeTags = _selectors(
  'HOTTEST_TAGS',
).fold(BooleanSelector.all, (selector, tag) => selector.intersection(tag));
final BooleanSelector _excludeTags = _selectors(
  'HOTTEST_EXCLUDE_TAGS',
).fold(BooleanSelector.none, (selector, tag) => selector.union(tag));

List<BooleanSelector> _selectors(String variable) => [
  for (final selector in (jsonDecode(Platform.environment[variable] ?? '[]') as List).cast<String>())
    BooleanSelector.parse(selector),
];

/// `--allow-network`, see [_NoNetwork].
final bool _allowNetwork = Platform.environment['HOTTEST_ALLOW_NETWORK'] == 'true';

/// Real HTTP clients, as without an override.
class _Network extends HttpOverrides {}

/// Whether this worker declares the test file at [path].
bool ownsFile(String path) => _declaring?.contains(path) ?? true;

// Only the first worker of a pool reports where the tests are, the runner
// takes the declarations from it. Collecting a trace for every test makes
// up most of a worker's start.
var _locate = Platform.environment['HOTTEST_LOCATE'] != 'false';

/// The root group of every declared file.
final List<Group> _fileGroups = [];

/// The path of every declared file, by its index in the file's tag.
final List<String> _filePaths = [];

/// Marks every group and test of a file with its index. The suite copies the
/// groups when it filters them for the platform, a tag survives that. Tags
/// have to be identifiers, so they can't hold the path itself.
const _fileTag = 'hottestFile';

/// The test file of a test in [groups], the suite's root group first.
String? _fileOf(List<Group> groups) {
  final tags = groups.elementAtOrNull(1)?.metadata.tags ?? const <String>{};
  final tag = tags.where((it) => it.startsWith(_fileTag)).firstOrNull;
  if (tag == null) {
    return null;
  }
  return _filePaths[int.parse(tag.substring(_fileTag.length))];
}

/// The parts of the project's dart_test.yaml that apply to every file, from
/// `HOTTEST_TEST_CONFIG`: a timeout, a platform selector and per tag a skip
/// and a timeout.
final Metadata _config = Metadata(
  chainStackTraces: Platform.environment['HOTTEST_CHAIN_STACK_TRACES'] == 'true' ? true : null,
).merge(_projectConfig);

final Metadata _projectConfig = () {
  final json = Platform.environment['HOTTEST_TEST_CONFIG'];
  if (json == null) {
    return Metadata();
  }
  final config = jsonDecode(json) as Map<String, dynamic>;
  Metadata parse(Map<String, dynamic> section) {
    final skip = section['skip'];
    final timeout = section['timeout'] as String?;
    final testOn = section['test_on'] as String?;
    return Metadata(
      timeout: timeout == null ? null : Timeout.parse(timeout),
      testOn: testOn == null ? null : PlatformSelector.parse(testOn),
      skip: skip == null ? null : skip != false,
      skipReason: skip is String ? skip : null,
    );
  }

  final tags = (config['tags'] as Map<String, dynamic>?) ?? const {};
  return parse(config).merge(
    Metadata(
      forTag: {
        for (final MapEntry(:key, :value) in tags.entries)
          BooleanSelector.parse(key): parse((value as Map<String, dynamic>?) ?? const {}),
      },
    ),
  );
}();

/// When spawning an isolate or engine to run a single test in per-test
/// isolation, the target test's position in its file so [_RecordingDeclarer]
/// can skip registering the other tests of that file.
int? _singleTestPosition;

/// Whether [declareFile] looked only for the test at [_singleTestPosition],
/// so tests of the file can be missing.
bool _declaredFiltered = false;

/// Declares the tests of the test file at [path] in a group named after it.
///
/// Every file gets a declarer of its own, as with dart test, so its main can
/// be async and declare tests after an await, and a flutter_test_config's
/// setUp only applies to the file it wraps.
///
/// The worker's own isolate of a Flutter project has the default test
/// binding. A file that installs another one fails to and is left out, see
/// [_notDeclared].
///
/// [testOn], [timeout], [skip] and [tags] come from the file's library
/// annotations, the project's dart_test.yaml applies below them.
Future<void> declareFile(
  String path,
  Future<void> Function() declare, {
  String? testOn,
  Timeout? timeout,
  Object? skip,
  List<String> tags = const [],
}) async {
  if (!ownsFile(path)) {
    return;
  }
  final target = _singleTestPosition;
  final canFilter =
      target != null &&
      testOn == null &&
      _config.testOn == PlatformSelector.all &&
      _config.forTag.isEmpty &&
      _includeTags == BooleanSelector.all &&
      _excludeTags == BooleanSelector.none;
  _declaredFiltered = canFilter;
  final filter = canFilter ? _TargetFilter(target) : null;
  final declarer = Declarer(
    collectTraces: _locate,
    metadata: _config.merge(
      Metadata(
        testOn: testOn == null ? null : PlatformSelector.parse(testOn),
        timeout: timeout,
        skip: skip == null ? null : skip != false,
        skipReason: skip is String ? skip : null,
        tags: [...tags, '$_fileTag${_filePaths.length}'],
      ),
    ),
  );
  _declaringFile = path;
  // What the worker itself read before.
  _recorder?.canReuse = true;
  _recorder?.take();
  try {
    // Not the binding's mock, which may only print in a test: a
    // flutter_test_config.dart like Flutter's own creates an HttpClient.
    await HttpOverrides.runWithHttpOverrides(
      () => declarer.declare(
        () => runZoned(declare, zoneValues: {#test.declarer: _RecordingDeclarer(declarer, path, filter: filter)}),
      ),
      _allowNetwork ? _Network() : _NoNetwork(),
    );
  } on Object catch (error, stack) {
    _notDeclared[path] = '$error\n$stack';
    return;
  } finally {
    _noteFonts(path);
    _noteReads([path], declaring: true);
    _declaringFile = null;
    _resetDirectory();
  }
  _filePaths.add(path);
  _fileGroups.add(declarer.build());
}

class _TargetFilter {
  _TargetFilter(this.targetPosition);

  final int targetPosition;
  int seen = 0;
}

/// The files that take down after their last test what they set up, with a
/// `tearDownAll` or with an `addTearDown` in a `setUpAll`. What is taken
/// down is a resource, like a database, that only one worker should start.
final _tearingDown = <String>{};

/// The files with a `setUpAll` of their own or of their config outside of any
/// group, where hottest adds some too, see [internalSetUpAll].
final _setUpAllFiles = <String>{};

/// Declares a `setUpAll` of hottest itself. It holds no resource, so it does
/// not keep the file on one worker.
void internalSetUpAll(void Function() body) {
  final declarer = Declarer.current!;
  (declarer is _RecordingDeclarer ? declarer._declarer : declarer).setUpAll(body);
}

/// Passes the declarations of the file at [_file] on to [_declarer], and
/// records which files tear down, which the declarer keeps to itself.
///
/// It forwards by name, so it fits every version of test_api, whose
/// declarer gained parameters over time.
class _RecordingDeclarer implements Declarer {
  _RecordingDeclarer(this._declarer, this._file, {this.filter, this.excluded = false, this.isInGroup = false});

  final Declarer _declarer;
  final String _file;
  final _TargetFilter? filter;
  final bool excluded;
  final bool isInGroup;

  /// [body] with this recorder as the declarer that `test`, `group` and
  /// `addTearDown` find, around the declarer the zone has by then.
  dynamic Function() _recording(Function body, {required bool around, bool? childExcluded}) {
    return () {
      _RecordingDeclarer recorder = this;
      if (around) {
        final isExcluded = childExcluded ?? excluded;
        recorder = _RecordingDeclarer(Declarer.current!, _file, filter: filter, excluded: isExcluded, isInGroup: true);
      }
      return runZoned(() => (body as dynamic)(), zoneValues: {#test.declarer: recorder});
    };
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final arguments = [...invocation.positionalArguments];
    final Function member;
    switch (invocation.memberName) {
      case #test:
        final target = filter;
        if (target != null) {
          if (excluded) {
            return null;
          }
          final testOn = invocation.namedArguments[#testOn];
          if (testOn is String && !PlatformSelector.parse(testOn).evaluate(_platform)) {
            return null;
          }
          if (target.seen++ != target.targetPosition) {
            return null;
          }
        }
        member = _declarer.test;
      case #group:
        bool childExcluded = excluded;
        if (!childExcluded) {
          final testOn = invocation.namedArguments[#testOn];
          if (testOn is String && !PlatformSelector.parse(testOn).evaluate(_platform)) {
            childExcluded = true;
          }
        }
        member = _declarer.group;
        // The group declares into a declarer of its own.
        arguments[1] = _recording(arguments[1] as Function, around: true, childExcluded: childExcluded);
      case #setUp:
        member = _declarer.setUp;
      case #tearDown:
        member = _declarer.tearDown;
      case #setUpAll:
        member = _declarer.setUpAll;
        if (!isInGroup) {
          _setUpAllFiles.add(_file);
        }
        // An addTearDown in it goes to the current declarer.
        arguments[0] = _recording(arguments[0] as Function, around: false);
      case #tearDownAll:
        member = _declarer.tearDownAll;
        if (!excluded) {
          _tearingDown.add(_file);
        }
      case #addTearDownAll:
        member = _declarer.addTearDownAll;
        _tearingDown.add(_file);
      default:
        return super.noSuchMethod(invocation);
    }
    return Function.apply(member, arguments, invocation.namedArguments);
  }
}

/// Tells the coordinator that the tearDownAll of [file] runs, so a crash
/// in it counts for [file], not for the test it would run next. Flushed, as
/// a crash exits before buffered output reaches the coordinator.
Future<void> _announceTearDown(String file) async {
  stdout.writeln('${protocolPrefix}TEARING_DOWN ${jsonEncode({'file': file})}');
  await stdout.flush();
}

/// The tearDownAll that [_announceTearDown] announced ended.
void _announceTornDown() => stdout.writeln('${protocolPrefix}TORN_DOWN {}');

Future<void> _runWorker(
  Future<void> Function() testMain,
  Future<void> Function(Future<void> Function() testMain) testExecutable, {
  String? engineFile,
  bool engineLocate = false,
  bool engineReportDeclarations = true,
  _SingleTest? singleTest,
  SendPort? engineReplies,
  ReceivePort? engineCommands,
  StreamIterator<Object?>? engineCommandIterator,
}) async {
  // In the engine or isolate of one file, see _isolation, which declares
  // only that file and takes its commands from the worker's isolate instead
  // of stdin.
  final SendPort? worker = engineReplies;
  _hostStdout ??= stdout;
  final engineHooks = <Object?>[];
  final engineSetUps = <String, Object?>{};
  if (engineFile != null) {
    _declaring = {engineFile};
    // Not through the worker, which waits for the result of the test. A test can
    // replace stdout later.
    final output = stdout;
    _recorder?.onFile = (path) {
      final read = _readsMessage(engineFile, [(ReadKind.path, path)], isComplete: true, declaring: false);
      final message = jsonEncode({
        'reads': [read],
      });
      try {
        output.writeln('${protocolPrefix}READS $message');
        return true;
        // The test streams into stdout right now.
        // ignore: avoid_catching_errors
      } on StateError {
        return false;
      }
    };
    _locate = engineLocate;
    _singleTestPosition = singleTest?.position;
  } else {
    _initialDirectory = Directory.current.path;
    // Every supported Flutter has it, since 3.19.
    if (registerPort != null && !DynamicLibrary.process().providesSymbol('Spawn')) {
      stderr.writeln("This Flutter's flutter_tester can't spawn engines, which hottest runs each test file in.");
      exit(1);
    }
  }

  // The worker's own isolate passes each file's tests on to an engine or
  // isolate of the file, which runs them.
  final relays = engineFile == null;

  // `RUN` commands that arrived, that were taken, and that arrived before the
  // last `CANCEL`.
  var arrivedRuns = 0;
  var takenRuns = 0;
  var cancelledRuns = 0;

  final pendingDrains = <String, Completer<void>>{};
  late final StreamIterator<String> commandsFromHost;
  if (relays) {
    final controller = StreamController<String>();
    // A profile drain must be answered even while a RUN command is waiting
    // for it. Keep reading stdin independently of the command iterator.
    commandsFromHost = StreamIterator(controller.stream);
    stdin
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (line.startsWith('DRAINED ')) {
              final id = line.substring('DRAINED '.length);
              pendingDrains.remove(id)?.complete();
              return;
            }
            if (line == 'HOOK_ACK') {
              _completeHookAck();
              return;
            }
            if (line == 'CANCEL') {
              cancelledRuns = arrivedRuns;
              return;
            }
            if (line.startsWith('RUN ')) {
              arrivedRuns++;
            }
            controller.add(line);
          },
          onError: controller.addError,
          onDone: () {
            for (final completer in pendingDrains.values) {
              if (!completer.isCompleted) {
                completer.complete();
              }
            }
            pendingDrains.clear();
            _coordinatorGone = true;
            _completeHookAck();
            controller.close();
          },
        );
    if (!await commandsFromHost.moveNext()) {
      throw StateError('Worker stdin closed before FILES');
    }
    final line = commandsFromHost.current;
    if (!line.startsWith('FILES ')) {
      throw const FormatException('Expected FILES before worker commands');
    }
    _declaring = (jsonDecode(line.substring('FILES '.length)) as List?)?.cast<String>().toSet();
  }

  // flutter_tester ends a spawned engine without pausing it at its exit, so
  // when profiling, the host reads the engine's CPU samples before it ends.
  final Future<void> Function(String isolateId)? drainIsolate = _profiling && registerPort != null
      ? (isolateId) async {
          final completer = pendingDrains[isolateId] = Completer<void>();
          stdout.writeln('${protocolPrefix}DRAIN_ISOLATE ${jsonEncode({'id': isolateId})}');
          await completer.future.timeout(
            const Duration(seconds: 5),
            onTimeout: () {
              pendingDrains.remove(isolateId);
            },
          );
        }
      : null;
  _FileEngine? engine;
  Future<void>? closingEngine;
  Future<void> awaitClosing() async {
    final pending = closingEngine;
    if (pending == null) {
      return;
    }
    closingEngine = null;
    try {
      await pending;
    } finally {
      _resetDirectory();
    }
  }

  Future<void> closeEngine({bool announceTearDown = true}) async {
    await awaitClosing();
    final current = engine;
    engine = null;
    final closeStartUs = _profiling && relays && current != null ? developer.Timeline.now : null;
    if (current != null && announceTearDown) {
      await _announceTearDown(current.file);
    }
    try {
      if (current != null) {
        await current.close(drainIsolate: drainIsolate);
      }
    } finally {
      _resetDirectory();
      if (current != null) {
        if (announceTearDown) {
          _announceTornDown();
        }
        if (closeStartUs != null) {
          stdout.writeln(
            '${protocolPrefix}FILE_CLOSE ${jsonEncode({'closeStartUs': closeStartUs, 'closeEndUs': developer.Timeline.now})}',
          );
        }
      }
    }
  }

  // Declares each file this isolate could not declare alone in a fresh
  // engine or isolate, one at a time, as each worker has one engine at a
  // time. A file that can't declare there either is undeclarable.
  Future<void> declareInEngines() async {
    if (engineFile != null) {
      // The engine is the fresh one.
      _undeclarable.addAll(_notDeclared);
      return;
    }
    for (final MapEntry(key: file, value: error) in _notDeclared.entries) {
      if (_engineTests.containsKey(file) || _undeclarable.containsKey(file)) {
        continue;
      }
      _FileEngine? declaring;
      try {
        declaring = await _FileEngine.spawn(file, testMain, testExecutable, locate: _locate, reportDeclarations: true);
        final threw = (declaring.declared['undeclarable'] as Map?)?[file] as String?;
        if (threw != null) {
          _undeclarable[file] = threw;
        } else {
          _engineTests[file] = declaring.declared['tests']! as List<Object?>;
          engineHooks.addAll(declaring.declared['hooks']! as List<Object?>);
          engineSetUps.addAll((declaring.declared['setUps']! as Map).cast<String, Object?>());
          _tearingDown.addAll((declaring.declared['tearsDown']! as List).cast<String>());
        }
      } on Object catch (engineError, stack) {
        if (_isolateFonts) {
          // It may have loaded fonts before it ended.
          _fontSources.add(file);
        }
        if (_recorder != null) {
          // What it read went with it.
          _addReads(file, const [], isComplete: false, declaring: true);
        }
        _undeclarable[file] = '$error\nand alone in a fresh engine: $engineError\n$stack';
      } finally {
        // Declaration engines have no test profile to drain.
        await declaring?.close();
        _resetDirectory();
      }
    }
  }

  final tests = <({Test test, List<Group> groups, String name})>[];
  // The indices in tests of each file's tests, in the order it declares them.
  final testsOfFile = <String, List<int>>{};

  // Builds the suite of the files declared so far. Files declared later
  // come last, so the indices of the tests before them stay.
  // A group belongs to one parent, so each file gets a root of its own, once.
  final rootOf = <Group, Group>{};
  final hookNames = <Test, String>{};
  final hookLocations = <Map<String, Object?>>[];
  // For each setUpAll of a file the positions of the tests that run it.
  final setUps = <String, List<List<int>>>{};
  Suite build() {
    final suite = Suite(Group.root(const []), SuitePlatform(Runtime.vm));
    tests.clear();
    testsOfFile.clear();
    hookNames.clear();
    hookLocations.clear();
    setUps.clear();
    final occurrences = <(String, String), int>{};
    void collect(Group group, List<Group> parents) {
      final groups = [...parents, group];
      final file = _fileOf(groups);
      final first = testsOfFile[file]?.length ?? 0;
      // Distinguish sibling groups with the same description, even when
      // per-test isolation filters out the other groups' test bodies.
      for (final hook in [group.setUpAll, group.tearDownAll]) {
        if (hook == null) {
          continue;
        }
        final number = occurrences.update((file!, hook.name), (n) => n + 1, ifAbsent: () => 1);
        final name = hookNames[hook] = number == 1 ? hook.name : '${hook.name} #$number';
        if (_locate) {
          hookLocations.add({'file': file, 'name': name, ..._location(hook, file)});
        }
      }
      for (final entry in group.entries) {
        if (entry is Group) {
          collect(entry, groups);
          continue;
        }
        if (entry is! Test) {
          continue;
        }
        // groups[1] is the group of the file, see declareFile.
        final file = _fileOf(groups);
        if (!entry.metadata.testOn.evaluate(_platform)) {
          continue;
        }
        final tags = entry.metadata.tags;
        if (!_includeTags.evaluate(tags.contains) || _excludeTags.evaluate(tags.contains)) {
          continue;
        }
        // Each file declares its tests without its path, which leads the name.
        (testsOfFile[file ?? ''] ??= []).add(tests.length);
        tests.add((test: entry, groups: groups, name: '$file ${entry.name}'));
      }
      // Only a full declaration knows the group's file positions. A
      // per-test engine may have filtered out every other test.
      final setup = group.setUpAll;
      if (setup != null && (engineFile == null || engineReportDeclarations)) {
        hookLocations.add({
          'file': file,
          'name': hookNames[setup],
          'first': first,
          'end': testsOfFile[file]?.length ?? first,
        });
        // groups[1] is the group of the file.
        if (groups.length > 2 || _setUpAllFiles.contains(file)) {
          final ofFile = testsOfFile[file] ?? const [];
          (setUps[file!] ??= []).add([
            for (int position = first; position < ofFile.length; position++)
              if (!tests[ofFile[position]].test.metadata.skip) position,
          ]);
        }
      }
    }

    for (final group in _fileGroups) {
      collect(rootOf[group] ??= Group.root([group]), const []);
    }
    return suite;
  }

  // Called again after a hot reload, so the tests run the reloaded code.
  Future<Suite> declare() async {
    if (_declaring != null) {
      // The files declared so far, also those this isolate could not.
      _declaring = {..._filePaths, ..._notDeclared.keys, ...?_declaring};
    }
    _notDeclared.clear();
    _engineTests.clear();
    engineHooks.clear();
    engineSetUps.clear();
    _undeclarable.clear();
    _fileGroups.clear();
    _filePaths.clear();
    _tearingDown.clear();
    _setUpAllFiles.clear();
    rootOf.clear();
    await testExecutable(testMain);
    await declareInEngines();
    return build();
  }

  // A worker that started with some of the files declares another one when
  // it gets its first test of it, as flutter test declares each file in the
  // process that runs it.
  Future<Suite> declareAlso(Set<String> files) async {
    final before = _declaring;
    _declaring = files;
    try {
      await testExecutable(testMain);
    } finally {
      // A worker that declares all files keeps doing so.
      _declaring = before == null ? null : {...before, ...files};
    }
    await declareInEngines();
    return build();
  }

  final declareStartUs = _profiling && relays ? developer.Timeline.now : 0;
  _watchFonts();
  _recordReads();
  var suite = await declare();
  if (_profiling && relays) {
    final count = _filePaths.length + _engineTests.length;
    stdout.writeln(
      '${protocolPrefix}SLICE ${jsonEncode({'name': count == 0 ? 'declare' : 'declare ($count files)', 'startUs': declareStartUs, 'endUs': developer.Timeline.now})}',
    );
  }

  final setUpAllDone = <Group>{};
  final activeGroups = <({Group group, List<Group> path, Test? tearDownAll})>[];

  // A test that skipped itself while it ran, with markTestSkipped, which
  // flutter test reports as skipped, not passed.
  var skippedWhileRunning = false;

  Future<List<String>> runLiveTest(Test test, List<Group> groups, StringBuffer output) async {
    final liveTest = test.load(suite, groups: groups);
    final errors = <String>[];
    liveTest.onMessage.listen((message) => output.writeln(message.text));
    liveTest.onError.listen((error) => errors.add('${error.error}\n${error.stackTrace}'));
    await liveTest.run();
    await liveTest.close();
    if (liveTest.state.result.isPassing) {
      skippedWhileRunning = liveTest.state.result == Result.skipped;
      return const [];
    }
    return errors.isEmpty ? ['failed without error (${liveTest.state.result})'] : errors;
  }

  Future<List<String>> runLive(Test test, List<Group> groups, StringBuffer output) async {
    final file = _fileOf(groups);
    hybridTestFile = file;
    return runZoned(() => runLiveTest(test, groups, output), zoneValues: {#test.runner.test_channel: hybridChannel});
  }

  final failedSetups = <Group, String>{};

  Future<void> sendHook(String type, Map<String, Object?> payload) async {
    if (worker != null) {
      final ack = ReceivePort();
      try {
        worker.send([type, payload, ack.sendPort]);
        await ack.first;
      } finally {
        ack.close();
      }
      return;
    }
    await _writeHook(type, payload);
  }

  // Relay hook boundaries through the parent worker and wait for the flush
  // ack before running the callback, so a bound stdout in user code cannot
  // break hook reporting and a synchronously blocking hook is still announced.
  Future<bool> runHook(Test hook, List<Group> path, String file, {required bool setup}) async {
    // test_api gives scaffold tests a fixed 12 minutes. Use the group's
    // configured timeout independently of the test that triggered the hook.
    final limit = path.last.metadata.timeout.apply(const Duration(seconds: 30))?.inMilliseconds;
    final start = {'file': file, 'name': hookNames[hook] ?? hook.name, 'setup': setup, 'timeoutMs': limit};
    await sendHook('HOOK_START', start);
    final output = StringBuffer();
    final errors = _currentErrors = <String>[];
    final startUs = developer.Timeline.now;
    // The coordinator owns the deadline. A local Future.timeout would
    // leave the callback running alongside the next group in this engine.
    errors.addAll(await runLive(hook, path, output));
    // The binding can report an error just after the live test ends.
    await Future<void>.delayed(Duration.zero);
    _currentErrors = null;
    final endUs = developer.Timeline.now;
    final done = {
      'startUs': startUs,
      'endUs': endUs,
      'errors': errors,
      if (output.isNotEmpty && (errors.isNotEmpty || _profiling)) 'output': output.toString(),
    };
    await sendHook('HOOK_DONE', done);
    return errors.isEmpty;
  }

  /// Tears down every active group from innermost back to [common], matching
  /// package:test's group-scoped `tearDownAll` lifecycle.
  Future<void> leaveGroupsTo(int common) async {
    while (activeGroups.length > common) {
      final leaving = activeGroups.removeLast();
      final tearDownAll = leaving.tearDownAll;
      if (tearDownAll != null) {
        final groupFile = _fileOf(leaving.path)!;
        if (worker == null) {
          await _announceTearDown(groupFile);
        }
        await runHook(tearDownAll, leaving.path, groupFile, setup: false);
        if (worker == null) {
          _announceTornDown();
        }
        if (_tearingDown.contains(_fileOf(leaving.path))) {
          setUpAllDone.remove(leaving.group);
        }
      }
    }
  }

  // Every message tells which files loaded fonts into the process so far.
  void send(String type, Map<String, Object?> payload) {
    // The worker's own isolate can't tell which file loads fonts late.
    _noteFonts(engineFile ?? 'unknown');
    if (engineFile != null) {
      _noteReads([engineFile], declaring: false);
    }
    final message = {
      ...payload,
      if (_fontSources.isNotEmpty) 'fontSources': [..._fontSources],
      if (_reads.isNotEmpty) 'reads': [..._reads],
    };
    _reads.clear();
    if (worker != null) {
      worker.send([type, message]);
      return;
    }
    stdout.writeln('$protocolPrefix$type ${jsonEncode(message)}');
  }

  // The tests of this isolate, then those of the files declared in an
  // engine.
  void sendReady() {
    if (engineFile != null && !engineReportDeclarations) {
      send('READY', <String, Object?>{});
      return;
    }
    send('READY', {
      'pid': pid,
      'hooks': [...hookLocations, ...engineHooks],
      'setUps': {...setUps, ...engineSetUps},
      'tearsDown': [..._tearingDown],
      'tests': [
        for (final t in tests)
          {
            'file': _fileOf(t.groups),
            'name': t.name,
            'timeoutMs': _timeoutMs(t.test),
            if (_locate) ..._location(t.test, _fileOf(t.groups)!),
          },
        for (final tests in _engineTests.values) ...tests,
      ],
      'undeclarable': _undeclarable,
    });
  }

  ReceivePort? activeCommands = engineCommands;

  /// Runs one declared test inside a child engine/isolate and sends `RESULT`.
  /// Returns `true` when the engine should auto-close immediately.
  Future<bool> executeDeclaredTest(
    int index,
    int position,
    String file,
    String? expectedName, {
    required bool filtered,
  }) async {
    var ofFile = testsOfFile[file];
    int? local;
    if (filtered && ofFile != null && ofFile.length == 1) {
      if (expectedName == null || tests[ofFile.first].name == expectedName) {
        local = ofFile.first;
      }
    }
    if (local == null && filtered && _undeclarable[file] == null) {
      // The test name or declaration order may have changed since listing.
      // Declare the full file to find the test by name.
      _singleTestPosition = null;
      suite = await declare();
      ofFile = testsOfFile[file];
    }
    if (ofFile == null) {
      final reason = switch (_undeclarable[file]) {
        final String error => 'its main threw: $error',
        null => 'it declared no tests',
      };
      final autoClose = engineFile != null && _isolatePerTest && !_profiling;
      send('RESULT', {
        'index': index,
        'ms': 0,
        'errors': ['$file could not be declared in worker $pid: $reason'],
        if (autoClose) 'autoClosing': true,
      });
      return autoClose;
    }
    if (local == null) {
      if (position < ofFile.length && (expectedName == null || tests[ofFile[position]].name == expectedName)) {
        local = ofFile[position];
      } else if (expectedName != null) {
        final byName = ofFile.where((i) => tests[i].name == expectedName).firstOrNull;
        if (byName == null) {
          final autoClose = engineFile != null && _isolatePerTest && !_profiling;
          send('RESULT', {
            'index': index,
            'ms': 0,
            'errors': ['$file did not declare "$expectedName" in this isolate'],
            if (autoClose) 'autoClosing': true,
          });
          return autoClose;
        }
        local = byName;
      } else {
        final autoClose = engineFile != null && _isolatePerTest && !_profiling;
        send('RESULT', {
          'index': index,
          'ms': 0,
          'errors': ['$file could not be declared in worker $pid: it declared fewer tests'],
          if (autoClose) 'autoClosing': true,
        });
        return autoClose;
      }
    }
    final (:test, :groups, name: _) = tests[local];
    if (test.metadata.skip) {
      final autoClose = engineFile != null && _isolatePerTest && !_profiling;
      send('RESULT', {
        'index': index,
        'ms': 0,
        'errors': const <String>[],
        'skipped': true,
        if (autoClose) 'autoClosing': true,
      });
      return autoClose;
    }
    // Leave any groups that are not ancestors of this test before starting the
    // test stopwatch or running the next group's setUpAll/setUp.
    var common = 0;
    while (common < activeGroups.length && common < groups.length && activeGroups[common].group == groups[common]) {
      common++;
    }
    await leaveGroupsTo(common);

    var blockedBy = groups.map((group) => failedSetups[group]).whereType<String>().firstOrNull;
    _initialSettings ??= flutterSettings?.call();
    _watchFonts();
    final setUpAllWatch = Stopwatch();
    for (var i = common; blockedBy == null && i < groups.length; i++) {
      final group = groups[i];
      final path = groups.sublist(0, i + 1);
      activeGroups.add((group: group, path: path, tearDownAll: group.tearDownAll));
      if (!setUpAllDone.add(group)) {
        continue;
      }
      final setUpAll = group.setUpAll;
      if (setUpAll != null) {
        setUpAllWatch.start();
        if (!await runHook(setUpAll, path, file, setup: true)) {
          blockedBy = failedSetups[group] = hookNames[setUpAll]!;
        }
        setUpAllWatch.stop();
      }
    }
    final output = StringBuffer();
    final testStartUs = _profiling ? developer.Timeline.now : null;
    final cpuStart = _threadCpuMicros();
    final stopwatch = Stopwatch()..start();
    final errors = _currentErrors = <String>[];
    skippedWhileRunning = false;
    final changedSettings = _changedSettings();
    _watchFonts();
    if (blockedBy == null) {
      errors.addAll(await runLive(test, groups, output));
    }
    // Failures the binding reports right after the test.
    await Future<void>.delayed(Duration.zero);
    _currentErrors = null;
    final testEndUs = _profiling ? developer.Timeline.now : null;
    final processCpuMicros = _profiling ? _processCpuMicros() : null;
    final hasTearDownAll = activeGroups.any((g) => g.tearDownAll != null) || _tearingDown.contains(file);
    final autoClose = engineFile != null && _isolatePerTest && !_profiling && !hasTearDownAll;
    SendPort? replyCommands;
    if (!autoClose && engineFile != null && activeCommands == null) {
      activeCommands = ReceivePort();
      replyCommands = activeCommands!.sendPort;
    }
    send('RESULT', {
      'index': index,
      'ms': blockedBy == null ? stopwatch.elapsedMilliseconds : 0,
      if (cpuStart != null) 'cpuMs': (_threadCpuMicros()! - cpuStart) ~/ 1000,
      if (processCpuMicros != null) 'processCpuMs': processCpuMicros ~/ 1000,
      if (_profiling) 'at': DateTime.now().millisecondsSinceEpoch,
      if (testStartUs != null && testEndUs != null) ...{
        'testName': test.name,
        'startUs': testStartUs,
        'endUs': testEndUs,
      },
      if (blockedBy != null) 'blockedBy': blockedBy,
      'reported': true,
      'setUpAllMs': setUpAllWatch.elapsedMilliseconds,
      if (_tearingDown.contains(file)) 'tearsDown': true,
      if (hasTearDownAll) 'hasTearDownAll': true,
      if (autoClose) 'autoClosing': true,
      if (replyCommands != null) 'commands': replyCommands,
      if (changedSettings.isNotEmpty) 'flutterSettings': changedSettings,
      'errors': errors,
      if (errors.isEmpty && skippedWhileRunning) 'skipped': true,
      if (errors.isNotEmpty || _profiling) 'output': output.toString(),
    });
    return autoClose;
  }

  // With --isolate-fonts, the coordinator replaces this process once an engine
  // ended by itself, and runs the tests it has queued here in the new one.
  var isReplaced = false;
  var autoClosing = false;
  if (singleTest != null && engineFile != null) {
    autoClosing = await executeDeclaredTest(
      singleTest.index,
      singleTest.position,
      engineFile,
      singleTest.expectedName,
      filtered: _declaredFiltered,
    );
  } else {
    sendReady();
  }

  Stream<String> commandStream() async* {
    if (engineCommandIterator != null) {
      while (await engineCommandIterator.moveNext()) {
        yield engineCommandIterator.current! as String;
      }
    } else if (activeCommands case final commands?) {
      await for (final message in commands) {
        yield message as String;
      }
    } else {
      while (await commandsFromHost.moveNext()) {
        yield commandsFromHost.current;
      }
    }
  }

  if (!autoClosing) {
    await for (final line in commandStream()) {
      if (line == 'EXIT') {
        break;
      }
      if (line == 'REDECLARE' || line.startsWith('DECLARE ')) {
        // Its declarations are of the code before the reload.
        await closeEngine();
      }
      if (line == 'REDECLARE') {
        // Any worker can be the first after a replacement.
        _locate = true;
        _resetDirectory();
        final redeclareStartUs = _profiling && relays ? developer.Timeline.now : 0;
        suite = await declare();
        if (_profiling && relays) {
          stdout.writeln(
            '${protocolPrefix}SLICE ${jsonEncode({'name': 'redeclare', 'startUs': redeclareStartUs, 'endUs': developer.Timeline.now})}',
          );
        }
        setUpAllDone.clear();
        failedSetups.clear();
        activeGroups.clear();
        sendReady();
        continue;
      }
      if (line.startsWith('DECLARE ')) {
        // Files no other worker declared, after a hot reload.
        final files = line.substring('DECLARE '.length).split('\t').toSet().difference({
          ..._filePaths,
          ..._notDeclared.keys,
        });
        final declareMoreStartUs = _profiling && relays ? developer.Timeline.now : 0;
        suite = await declareAlso(files);
        if (_profiling && relays) {
          stdout.writeln(
            '${protocolPrefix}SLICE ${jsonEncode({'name': 'declare (${files.length} files)', 'startUs': declareMoreStartUs, 'endUs': developer.Timeline.now})}',
          );
        }
        sendReady();
        continue;
      }
      if (line == 'CLOSE_ENGINE') {
        await closeEngine();
        send('ENGINE_CLOSED', const {});
        continue;
      }
      if (!line.startsWith('RUN ') || isReplaced) {
        continue;
      }
      // `RUN <index> <position> <file>[\t<jsonName>]`: the test at that
      // position of the file, which its engine or isolate declares.
      final body = line.substring(4);
      final tab = body.indexOf('\t');
      final header = tab < 0 ? body : body.substring(0, tab);
      final expectedName = tab < 0 ? null : jsonDecode(body.substring(tab + 1)) as String;
      final parts = header.split(' ');
      final index = int.parse(parts[0]);
      final position = int.parse(parts[1]);
      final file = parts.sublist(2).join(' ');
      if (relays) {
        takenRuns++;
        try {
          if (takenRuns > cancelledRuns && (_isolatePerTest && !_profiling || engine?.file != file)) {
            await closeEngine();
          }
          // Not checked before, the tearDownAll of the file before can take a
          // while.
          if (takenRuns <= cancelledRuns) {
            send('RESULT', {'index': index, 'ms': 0, 'errors': const <String>[], 'notRun': true});
            continue;
          }
          final Map<String, Object?> result;
          if (_isolatePerTest && !_profiling) {
            final ran = await _FileEngine.runSingle(
              file,
              testMain,
              testExecutable,
              singleTest: (index: index, position: position, expectedName: expectedName),
            );
            engine = ran.engine;
            result = ran.result;
          } else {
            if (engine?.file != file) {
              final fileStartUs = _profiling ? developer.Timeline.now : 0;
              engine = await _FileEngine.spawn(file, testMain, testExecutable);
              if (_profiling) {
                send('FILE_OPEN', {'file': file, 'startUs': fileStartUs, 'spawnEndUs': developer.Timeline.now});
              }
            }
            result = await engine!.run(index, position, expectedName: expectedName);
          }
          final engineAutoClosing = result.remove('autoClosing') == true;
          final hasTearDownAll = result.remove('hasTearDownAll') == true;
          final failed = (result['errors']! as List).isNotEmpty && result['skipped'] != true;
          if (failed) {
            result['ranAlone'] = engine!.positions.length == 1;
          }
          send('RESULT', result);
          if (_isolatePerTest) {
            if (engineAutoClosing) {
              // The engine is already ending itself on a fresh timer task;
              // overlap its exit with the coordinator round-trip and await it
              // before spawning the next engine or exiting.
              final current = engine!;
              engine = null;
              closingEngine = current.finishAutoClose();
            } else {
              await closeEngine(announceTearDown: hasTearDownAll);
            }
          }
        } on Object catch (error, stack) {
          if (_isolateFonts) {
            isReplaced = true;
            // The engine may have loaded fonts before it ended.
            _fontSources.add(file);
          }
          if (engine == null && _recorder != null) {
            // It ended before it told what it read. closeEngine tells for others.
            _addReads(file, const [], isComplete: false, declaring: false);
          }
          try {
            await closeEngine();
          } on Object {
            engine = null;
            closingEngine = null;
            _resetDirectory();
          }
          send('RESULT', {
            'index': index,
            'ms': 0,
            'infraFailure': true,
            'errors': ['engine for $file failed: $error\n$stack'],
          });
        }
        continue;
      }
      if (await executeDeclaredTest(index, position, file, expectedName, filtered: false)) {
        autoClosing = true;
        break;
      }
    }
  }

  if (autoClosing) {
    // No tearDownAlls and not profiling: end directly from a fresh timer task
    // without waiting for an EXIT round-trip or sending BYE.
    activeCommands?.close();
    Timer.run(() => Isolate.current.kill(priority: Isolate.immediate));
    return;
  }

  await closeEngine();
  await leaveGroupsTo(0);
  final drainId = activeCommands != null && _profiling && lookupPort != null
      ? developer.Service.getIsolateId(Isolate.current)
      : null;
  send('BYE', {if (drainId != null) 'isolateId': drainId});
  if (activeCommands != null || engineFile != null) {
    if (drainId != null) {
      // Keep this Flutter engine isolate alive until the host drains its CPU
      // samples and the parent worker kills it, because flutter_tester destroys
      // spawned root isolates without emitting PauseExit.
      await Completer<void>().future;
    }
    // Only this engine ends, a timer or port a test left open keeps it
    // from ending by itself.
    activeCommands?.close();
    // flutter_tester runs the microtasks of every engine from one shared
    // queue: an engine that dies with microtasks still queued crashes the
    // process when they run. A fresh timer task starts with none queued,
    // and the immediate kill ends the engine before it queues any.
    Timer.run(() => Isolate.current.kill(priority: Isolate.immediate));
    return;
  }
  exit(0);
}

/// The first frame in the file that declares the test.
Map<String, Object?> _location(Test test, String file) {
  final frames = test.trace?.frames ?? const [];
  final declaration = frames.where((it) => it.uri.path.endsWith('/$file')).firstOrNull;
  return {
    if (declaration != null) ...{
      'url': declaration.uri.toString(),
      'line': declaration.line,
      'column': declaration.column,
    },
  };
}

/// When the test's own timeout fails it, null for `Timeout.none`. A plain
/// test gets 30 seconds scaled by its timeout, like `dart test` and
/// `flutter test`, a `testWidgets` the binding's fixed one.
int? _timeoutMs(Test test) => test.metadata.timeout.apply(const Duration(seconds: 30))?.inMilliseconds;

/// Scratch memory for `clock_gettime` and `getrusage`, which write a few
/// 64 bit words.
final Pointer<Int64> _cpuTimeBuffer = DynamicLibrary.process()
    .lookupFunction<Pointer<Void> Function(IntPtr), Pointer<Void> Function(int)>('malloc')(256)
    .cast();

/// `clock_gettime`, on the systems where it has a clock for the CPU time of
/// a thread.
final int Function(int clock, Pointer<Int64> time)? _clockGettime = () {
  if (!Platform.isMacOS && !Platform.isLinux) {
    return null;
  }
  return DynamicLibrary.process()
      .lookupFunction<Int32 Function(Int32, Pointer<Int64>), int Function(int, Pointer<Int64>)>('clock_gettime');
}();

/// `getrusage`, which Windows lacks.
final int Function(int who, Pointer<Int64> usage)? _getrusage = () {
  if (Platform.isWindows) {
    return null;
  }
  return DynamicLibrary.process()
      .lookupFunction<Int32 Function(Int32, Pointer<Int64>), int Function(int, Pointer<Int64>)>('getrusage');
}();

/// CPU time of the isolate's thread, which runs the tests, so a test that
/// waits in real time shows less of it than its wall time.
int? _threadCpuMicros() {
  final clockGettime = _clockGettime;
  if (clockGettime == null) {
    return null;
  }
  // CLOCK_THREAD_CPUTIME_ID, a timespec of seconds and nanoseconds.
  clockGettime(Platform.isMacOS ? 16 : 3, _cpuTimeBuffer);
  return _cpuTimeBuffer[0] * 1000000 + _cpuTimeBuffer[1] ~/ 1000;
}

/// CPU time of the whole process so far, all threads, for `HOTTEST_PROFILE`,
/// null on Windows.
int? _processCpuMicros() {
  final getrusage = _getrusage;
  if (getrusage == null) {
    return null;
  }
  // RUSAGE_SELF. User and system time come first, as timevals of 64 bit
  // seconds and microseconds that take 32 bits on macOS.
  getrusage(0, _cpuTimeBuffer);
  final buffer = _cpuTimeBuffer;
  return buffer[0] * 1000000 + (buffer[1] & 0xFFFFFFFF) + buffer[2] * 1000000 + (buffer[3] & 0xFFFFFFFF);
}
