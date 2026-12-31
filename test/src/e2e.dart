/// Helpers for end-to-end tests that run hottest as a process on a fixture
/// project in a temp directory, like a user would.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'hottest_binary.dart';

/// The `flutter` executable that creates Flutter fixtures, from
/// `FLUTTER_ROOT` or the PATH, null without a Flutter SDK.
final String? flutterExecutable = () {
  final name = Platform.isWindows ? 'flutter.bat' : 'flutter';
  final root = Platform.environment['FLUTTER_ROOT'];
  final candidates = [
    if (root != null && root.isNotEmpty) '$root/bin/$name',
    for (final directory in (Platform.environment['PATH'] ?? '').split(Platform.isWindows ? ';' : ':'))
      if (directory.isNotEmpty) '$directory/$name',
  ];
  return candidates.where((it) => File(it).existsSync()).firstOrNull;
}();

/// The skip reason of tests that need a Flutter SDK, false when there is one.
Object get skipWithoutFlutter {
  if (flutterExecutable == null) {
    return 'No Flutter SDK: put flutter on the PATH or set FLUTTER_ROOT to run these tests.';
  }
  return false;
}

/// Runs a command in a terminal of its own, which stdin and stdout lead to.
const _terminal = '''
import fcntl, os, pty, select, signal, struct, subprocess, sys, termios

m, s = pty.openpty()
fcntl.ioctl(s, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
def control():
    # Ctrl+C only interrupts the processes of a controlling terminal.
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
p = subprocess.Popen(sys.argv[1:], stdin=s, stdout=s, stderr=s, close_fds=True, preexec_fn=control)
try:
    os.close(s)
    inputs = [m, 0]
    while True:
        ready, _, _ = select.select(inputs, [], [])
        if 0 in ready:
            data = os.read(0, 4096)
            if data:
                os.write(m, data)
            else:
                inputs.remove(0)
        if m in ready:
            try:
                data = os.read(m, 4096)
            except OSError: # The end, on Linux.
                break
            if not data:
                break
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
    sys.exit(p.wait())
finally:
    # Also the compiler and the workers of hottest.
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except OSError:
        pass
''';

/// A project in a temp directory, with a cache of its own for hottest.
class Fixture {
  Fixture._(this.temp, this.root, this.cache, this.hottest);

  final Directory temp;

  /// The path of [HottestBinary].
  final String hottest;

  /// The project, symlinks resolved, as hottest sees its cwd.
  final String root;
  final String cache;

  static ({Directory temp, String root, String cache}) _dirs(String prefix) {
    final temp = Directory.systemTemp.createTempSync(prefix);
    final root = (Directory('${temp.path}/fixture')..createSync()).resolveSymbolicLinksSync();
    final cache = (Directory('${temp.path}/cache')..createSync()).resolveSymbolicLinksSync();
    return (temp: temp, root: root, cache: cache);
  }

  /// Deletes [temp] of a fixture whose setup failed.
  static void _discard(Directory temp) {
    try {
      temp.deleteSync(recursive: true);
    } on FileSystemException {
      // Left to the OS, the setup error is what matters.
    }
  }

  /// A Flutter app named `fixture` that depends on flutter_test, resolved
  /// with `flutter pub get --offline` from the packages the SDK pinned.
  static Future<Fixture> flutter(String prefix) async {
    final (:temp, :root, :cache) = _dirs(prefix);
    final hottest = HottestBinary.path;
    try {
      return await _flutter(root, cache, temp, hottest);
    } catch (_) {
      _discard(temp);
      rethrow;
    }
  }

  /// What `flutter pub get` wrote, the same for each fixture.
  static final Map<String, String> _flutterPackages = {};

  static Future<Fixture> _flutter(String root, String cache, Directory temp, Future<String> hottest) async {
    File('$root/pubspec.yaml').writeAsStringSync('''
name: fixture
publish_to: none
environment:
  sdk: ^3.3.0
dependencies:
  flutter:
    sdk: flutter
dev_dependencies:
  flutter_test:
    sdk: flutter
''');
    // As in _dart.
    File('$root/pubspec.yaml').setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 5)));
    if (_flutterPackages.isNotEmpty) {
      Directory('$root/.dart_tool').createSync();
      for (final MapEntry(key: path, value: content) in _flutterPackages.entries) {
        File('$root/$path').writeAsStringSync(content);
      }
      return Fixture._(temp, root, cache, await hottest);
    }
    final flutter = flutterExecutable!;
    var result = await Process.run(
      flutter,
      ['pub', 'get', '--offline'],
      workingDirectory: root,
      runInShell: Platform.isWindows,
    );
    if (result.exitCode != 0) {
      // A pub cache that lacks a package the SDK pins, like on a fresh CI
      // runner that never ran pub get for a Flutter app.
      result = await Process.run(flutter, ['pub', 'get'], workingDirectory: root, runInShell: Platform.isWindows);
    }
    if (result.exitCode != 0) {
      throw StateError('flutter pub get failed in $root:\n${result.stdout}\n${result.stderr}');
    }
    for (final path in ['pubspec.lock', '.dart_tool/package_config.json', '.dart_tool/package_graph.json']) {
      final file = File('$root/$path');
      if (file.existsSync()) {
        _flutterPackages[path] = file.readAsStringSync();
      }
    }
    return Fixture._(temp, root, cache, await hottest);
  }

  /// A Dart package named `fixture` that depends on test, offline: it
  /// reuses the package config of hottest's checkout, which has test.
  static Future<Fixture> dart(String prefix) async {
    final (:temp, :root, :cache) = _dirs(prefix);
    final hottest = HottestBinary.path;
    try {
      return await _dart(root, cache, temp, hottest);
    } catch (_) {
      _discard(temp);
      rethrow;
    }
  }

  static Future<Fixture> _dart(String root, String cache, Directory temp, Future<String> hottest) async {
    final sourceConfigFile = File(HottestBinary.packages);
    final sourceConfigDir = sourceConfigFile.parent.uri;
    final config = jsonDecode(sourceConfigFile.readAsStringSync()) as Map<String, dynamic>;
    final packages = [
      for (final raw in (config['packages'] as List).cast<Map<String, dynamic>>())
        {...raw, 'rootUri': sourceConfigDir.resolve(raw['rootUri'] as String).toString()},
      {'name': 'fixture', 'rootUri': Directory(root).uri.toString(), 'packageUri': 'lib/', 'languageVersion': '3.5'},
    ];
    // Older than the package config, which hottest otherwise refuses.
    final past = DateTime.now().subtract(const Duration(minutes: 5));
    File('$root/pubspec.yaml')
      ..writeAsStringSync('name: fixture\nenvironment:\n  sdk: ^3.5.0\ndev_dependencies:\n  test: any\n')
      ..setLastModifiedSync(past);
    File('$root/.dart_tool/package_config.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode({...config, 'packages': packages}));
    return Fixture._(temp, root, cache, await hottest);
  }

  void write(String path, String content) {
    File('$root/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  }

  void delete(String path) {
    final file = File('$root/$path');
    if (file.existsSync()) {
      file.deleteSync();
    }
  }

  void dispose() {
    try {
      temp.deleteSync(recursive: true);
    } on FileSystemException {
      // On Windows, a worker that is still exiting holds its files open. The
      // directory is in the system temp, which the OS cleans up.
    }
  }

  Map<String, String> get environment {
    return {
      ...Platform.environment,
      'XDG_CACHE_HOME': cache,
      'LOCALAPPDATA': cache,
      'HOTTEST_NO_UPDATE_CHECK': '1',
      ...HottestBinary.environment,
    };
  }

  /// Enough code to keep coverage collection busy while a hook finishes
  /// just after its timeout. The tests call covered() before the timeout.
  static final largeCoverageLibrary = [
    'int covered() {',
    '  var sum = 0;',
    for (var i = 0; i < 20000; i++) '  if (sum < 0) sum += $i;',
    '  return sum + 1;',
    '}',
    for (var i = 0; i < 40000; i++) 'int unused$i(int a) => a > $i ? a : $i;',
  ].join('\n');

  /// Source of `lib/runs.dart`, whose `recordRun` the fixture tests call to
  /// count how often each of them ran, see [runCounts].
  static const runsLibrary = '''
import 'dart:io';

void recordRun(String name) {
  // Not among the files that --watch reruns tests for.
  File('build/runs.log').writeAsStringSync('\$name\\n', mode: FileMode.append, flush: true);
}

/// Takes long while the test wants to save something during the run, see
/// [Fixture.runSlow].
Future<void> slow() async {
  if (File('build/slow').existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 600));
  }
}
''';

  /// A test that the other tests of [WatchSession.settle] are compared with.
  static String quietTest({String package = 'test/test.dart'}) =>
      '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:$package';

void main() => test('none', () {
  File('quiet.txt').existsSync();
  recordRun('none');
});
''';

  /// Each `slow()` of the tests takes 600ms from now on.
  void runSlow() => write('build/slow', '');

  void runFast() => delete('build/slow');

  /// Until a test recorded [name], returns all that ran since the last [runCounts].
  Future<Map<String, int>> waitForRun(String name) async {
    final waited = Stopwatch()..start();
    final Map<String, int> runs = {};
    while (!runs.containsKey(name)) {
      if (waited.elapsed > const Duration(seconds: 60)) {
        fail('$name did not run, only $runs');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      _addRuns(runs, runCounts());
    }
    return runs;
  }

  static void _addRuns(Map<String, int> runs, Map<String, int> more) {
    for (final MapEntry(key: name, value: count) in more.entries) {
      runs.update(name, (it) => it + count, ifAbsent: () => count);
    }
  }

  int _countedRuns = 0;

  /// How often each test ran since the last call, by the name it recorded.
  Map<String, int> runCounts() {
    final log = File('$root/build/runs.log');
    final counts = <String, int>{};
    if (!log.existsSync()) {
      return counts;
    }
    // Without the end of a line that a test still writes.
    final lines = log.readAsStringSync().split('\n')..removeLast();
    for (final line in lines.skip(_countedRuns)) {
      if (line.isNotEmpty) {
        counts.update(line, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    _countedRuns = lines.length;
    return counts;
  }

  /// Runs hottest once with a JSON file reporter and parses every test
  /// outcome by name. Prints the log of CI, also where no CI runs.
  Future<RunOutcome> run(List<String> args, {Map<String, String> extraEnvironment = const {}}) async {
    final report = File('$root/report_${DateTime.now().microsecondsSinceEpoch}.json');
    final result = await Process.run(
      Platform.resolvedExecutable,
      _command(['--live=log', '--file-reporter=json:${report.path}', ...args]),
      workingDirectory: root,
      environment: {...environment, ...extraEnvironment},
      // hottest prints UTF-8, like ⚠, which the code page of Windows garbles.
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    final outcomes = <String, ({String result, bool skipped})>{};
    final durations = <String, Duration>{};
    final suites = <String>{};
    final namesById = <int, String>{};
    final startedAt = <int, int>{};
    if (report.existsSync()) {
      for (final line in report.readAsLinesSync()) {
        if (line.trim().isEmpty) {
          continue;
        }
        final event = jsonDecode(line) as Map<String, dynamic>;
        switch (event['type']) {
          case 'suite':
            final suite = event['suite'] as Map<String, dynamic>;
            if (suite['path'] case final String path) {
              suites.add(path);
            }
          case 'testStart':
            final test = event['test'] as Map<String, dynamic>;
            namesById[test['id'] as int] = test['name'] as String;
            startedAt[test['id'] as int] = event['time'] as int;
          case 'testDone':
            final id = event['testID'] as int;
            final name = namesById[id]!;
            if (event['hidden'] != true) {
              outcomes[name] = (result: event['result'] as String, skipped: event['skipped'] == true);
            }
            // The report adds up the durations hottest measured, see
            // TestReport.toJsonEvents.
            durations[name] = Duration(milliseconds: (event['time'] as int) - startedAt[id]!);
        }
      }
      report.deleteSync();
    }
    return RunOutcome(
      exitCode: result.exitCode,
      stdout: '${result.stdout}',
      stderr: '${result.stderr}',
      tests: outcomes,
      durations: durations,
      suites: suites,
    );
  }

  /// What `dart` runs hottest with.
  List<String> _command(List<String> args) => ['--packages=${HottestBinary.packages}', hottest, ...args];

  /// What `python3` runs hottest in a terminal with.
  List<String> _terminalCommand(List<String> args) {
    return ['-c', _terminal, Platform.resolvedExecutable, ..._command(args)];
  }

  /// A local run even when the tests run on CI.
  Map<String, String> get localEnvironment => environment
    ..removeWhere(
      (key, _) => const {'CI', 'TF_BUILD', 'TEAMCITY_VERSION', 'JENKINS_URL', 'CODEBUILD_BUILD_ID'}.contains(key),
    );

  Map<String, String> get _terminalEnvironment => {...localEnvironment, 'TERM': 'xterm-256color'};

  /// Runs hottest with redirected output, as in a local script.
  Future<ProcessResult> runLocal(List<String> args, {Map<String, String> extraEnvironment = const {}}) async {
    return await Process.run(
      Platform.resolvedExecutable,
      _command(args),
      workingDirectory: root,
      environment: {...localEnvironment, ...extraEnvironment},
      includeParentEnvironment: false,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
  }

  /// Runs hottest once in a terminal, which Windows can't.
  Future<({int exitCode, String output})> runInTerminal(List<String> args, {String term = 'xterm-256color'}) async {
    final result = await Process.run(
      'python3',
      _terminalCommand(args),
      workingDirectory: root,
      environment: {...localEnvironment, 'TERM': term},
      includeParentEnvironment: false,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    return (exitCode: result.exitCode, output: '${result.stdout}${result.stderr}');
  }

  /// Starts `hottest --watch` with [args], killed at the end of the test.
  ///
  /// Windows can't run it [inTerminal].
  Future<WatchSession> watch(List<String> args, {bool inTerminal = false}) async {
    final process = await Process.start(
      inTerminal ? 'python3' : Platform.resolvedExecutable,
      inTerminal ? _terminalCommand(['--watch', ...args]) : _command(['--watch', ...args]),
      workingDirectory: root,
      environment: inTerminal ? _terminalEnvironment : localEnvironment,
      includeParentEnvironment: false,
    );
    final session = WatchSession._(process, this);
    addTearDown(session._kill);
    // Also when the test timed out.
    addTearDown(() => printOnFailure(session.log));
    return session;
  }
}

/// A test that passed, failed or was skipped, as the JSON reporter says.
const passed = (result: 'success', skipped: false);
const failed = (result: 'failure', skipped: false);
const skipped = (result: 'success', skipped: true);

class RunOutcome {
  RunOutcome({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    required this.tests,
    required this.durations,
    required this.suites,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
  final Map<String, ({String result, bool skipped})> tests;

  /// How long each test took, as hottest measured it.
  final Map<String, Duration> durations;

  /// Test file paths reported in JSON suite events.
  final Set<String> suites;

  String get combined => 'exit=$exitCode\nstdout:\n$stdout\nstderr:\n$stderr';
}

/// A running `hottest --watch`, driven through stdin and stdout like a user
/// does in a terminal.
class WatchSession {
  WatchSession._(this._process, this._fixture) {
    void collect(String line) {
      _lines.add(line);
      _wake();
    }

    // Writing to a process that exited throws, its exit code says enough.
    _process.stdin.done.ignore();
    _output = _process.stdout
        .transform(utf8.decoder)
        .map((chunk) {
          _raw.write(chunk);
          return chunk;
        })
        .transform(const LineSplitter())
        .listen(collect);
    final stdoutDone = _output.asFuture<void>();
    final stderrDone = _process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) => collect('stderr: $line'))
        .asFuture<void>();
    // Exited once its last lines arrived too, which may come after the exit
    // code, so a failure shows all it printed.
    unawaited(
      Future.wait([stdoutDone, stderrDone]).then((_) async {
        _exited.complete(_exitCode = await _process.exitCode);
        _wake();
      }),
    );
  }

  final Process _process;
  final Fixture _fixture;
  late final StreamSubscription<String> _output;
  final _lines = <String>[];
  final _raw = StringBuffer();
  int? _exitCode;

  /// The exit code, once [log] is complete.
  final _exited = Completer<int>();

  /// Completes on the next line or the exit, while [next] waits for one.
  Completer<void>? _waiter;

  void _wake() {
    _waiter?.complete();
    _waiter = null;
  }

  /// Lines before this one were returned by [next] already.
  var _cursor = 0;

  String get log => _lines.join('\n');

  /// All of stdout, with the escape codes and line ends that [log] splits.
  String get raw => _raw.toString();

  /// The next line that contains [pattern], after the last one this
  /// returned. Fails the test when none comes.
  Future<String> next(Pattern pattern, {Duration timeout = const Duration(seconds: 90)}) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      for (; _cursor < _lines.length; _cursor++) {
        final line = _lines[_cursor];
        if (line.contains(pattern)) {
          _cursor++;
          return line;
        }
      }
      final left = deadline.difference(DateTime.now());
      if (left.isNegative || _exitCode != null) {
        fail('hottest --watch printed no line with $pattern (exit $_exitCode)');
      }
      final waiter = _waiter = Completer<void>();
      final timer = Timer(left, _wake);
      await waiter.future;
      timer.cancel();
    }
  }

  /// The summary line of a run with exactly [passed] passed and [failed]
  /// failed tests, none skipped or flaky, with [filter]:
  /// `12:16:42  done: ✗ 1 failed  ✓ 1 passed  in 12ms on 1 workers  (filter: all)  => 1 of 2 tests fail`.
  Future<String> nextSummary({
    required int passed,
    int failed = 0,
    String filter = 'all',
    Iterable<String> states = const ['done'],
  }) {
    final failures = failed == 0 ? '' : '✗ $failed failed  ';
    final state = states.map(RegExp.escape).join('|');
    return next(
      RegExp('^[0-9:]{8}  ($state): $failures✓ $passed passed  in .*\\(filter: ${RegExp.escape(filter)}\\)(  =>.*)?\$'),
    );
  }

  int _quietSaves = 0;

  /// What ran since the last [Fixture.runCounts], once nothing reruns anymore.
  ///
  /// Saves a file that only [Fixture.quietTest] reads until that is all that
  /// runs. Changes are handled in order, so whatever a run before it wrote or
  /// a save caused has rerun by then, without waiting for some time. [next]
  /// continues after it.
  Future<Map<String, int>> settle() async {
    final Map<String, int> runs = _fixture.runCounts();
    for (int round = 0; round < 6; round++) {
      // Until the save has a later time than the end of the run before.
      await Future<void>.delayed(Duration(milliseconds: Platform.isWindows ? 1100 : 100));
      Fixture._addRuns(runs, _fixture.runCounts());
      final before = _lines.length;
      _fixture.write('quiet.txt', '${_quietSaves++}');
      final reruns = await _fixture.waitForRun('none');
      _cursor = before;
      await next('  (filter: ');
      // Another change can be part of the same run, with tests after this one,
      // or the summary is that of a run before.
      Fixture._addRuns(reruns, _fixture.runCounts());
      final isOnlyChange = _lines.sublist(before, _cursor).any((it) => it.endsWith('  quiet.txt changed'));
      Fixture._addRuns(runs, reruns);
      if (isOnlyChange && reruns.length == 1) {
        return runs..remove('none');
      }
    }
    fail('hottest --watch reruns $runs without an end');
  }

  /// Types [line] and presses enter.
  void send(String line) => _process.stdin.writeln(line);

  /// Quits with `q` and returns the exit code.
  Future<int> quit() {
    send('q');
    return _process.exitCode.timeout(
      const Duration(seconds: 30),
      onTimeout: () => fail('hottest --watch did not quit'),
    );
  }

  int get pid => _process.pid;

  /// Ends stdin, as when nobody can type anything anymore.
  Future<void> closeInput() => _process.stdin.close();

  /// Stops reading stdout, as `| head -1` does. Nothing more is in [log].
  Future<void> closeOutput() => _output.cancel();

  /// The exit code, once hottest ends by itself.
  Future<int> get exitCode =>
      _process.exitCode.timeout(const Duration(seconds: 30), onTimeout: () => fail('hottest --watch did not end'));

  /// Sends [signal] and returns the exit code, once [log] is complete.
  Future<int> signal(ProcessSignal signal) {
    _process.kill(signal);
    return _exitAfter('$signal');
  }

  /// Presses Ctrl+C in a terminal and returns the exit code, once [log] is
  /// complete.
  Future<int> interrupt() {
    _process.stdin.write('\x03');
    return _exitAfter('Ctrl+C');
  }

  Future<int> _exitAfter(String action) {
    return _exited.future.timeout(
      const Duration(seconds: 30),
      onTimeout: () => fail('$action did not end hottest --watch'),
    );
  }

  /// Quits like a user, so hottest ends its workers and compiler, and
  /// kills it when it doesn't.
  Future<void> _kill() async {
    if (_exitCode != null) {
      return;
    }
    send('q');
    // In a terminal, only SIGTERM also ends what runs in it.
    for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigkill]) {
      try {
        await _process.exitCode.timeout(const Duration(seconds: 10));
        return;
      } on TimeoutException {
        _process.kill(signal);
      }
    }
    await _process.exitCode;
  }
}

/// Not for a zombie, which nobody waited for yet.
bool isProcessRunning(int pid) {
  if (Platform.isWindows) {
    return (Process.runSync('tasklist', ['/FI', 'PID eq $pid', '/NH']).stdout as String).contains(' $pid ');
  }
  final state = Process.runSync('ps', ['-o', 'stat=', '-p', '$pid']).stdout as String;
  return state.trim().isNotEmpty && !state.trim().startsWith('Z');
}
