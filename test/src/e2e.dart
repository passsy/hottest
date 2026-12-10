/// Helpers for end-to-end tests that run hottest as a process on a fixture
/// project in a temp directory, like a user would.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

final hottestEntry = File('bin/hottest.dart').absolute.path;
final _hottestRoot = Directory.current.absolute.path;
final _hottestPackages = File('.dart_tool/package_config.json').absolute.path;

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

/// A project in a temp directory, with a cache of its own for hottest.
class Fixture {
  Fixture._(this.temp, this.root, this.cache, this.hottest);

  final Directory temp;

  /// hottest compiled to a kernel, which starts in a few hundred
  /// milliseconds, where bin/hottest.dart compiles for seconds on every run.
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

  static Future<String> _compileHottest(Directory temp) async {
    final kernel = '${temp.path}/hottest.dill';
    final result = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'kernel',
      '--packages=$_hottestPackages',
      hottestEntry,
      '-o',
      kernel,
    ]);
    if (result.exitCode != 0) {
      throw StateError('Compiling hottest failed:\n${result.stdout}\n${result.stderr}');
    }
    return kernel;
  }

  /// A Flutter app named `fixture` that depends on flutter_test, resolved
  /// with `flutter pub get --offline` from the packages the SDK pinned.
  static Future<Fixture> flutter(String prefix) async {
    final (:temp, :root, :cache) = _dirs(prefix);
    try {
      return await _flutter(temp, root, cache);
    } catch (_) {
      temp.deleteSync(recursive: true);
      rethrow;
    }
  }

  static Future<Fixture> _flutter(Directory temp, String root, String cache) async {
    final hottest = _compileHottest(temp);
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
    return Fixture._(temp, root, cache, await hottest);
  }

  /// A Dart package named `fixture` that depends on test, offline: it
  /// reuses the package config of hottest's checkout, which has test.
  static Future<Fixture> dart(String prefix) async {
    final (:temp, :root, :cache) = _dirs(prefix);
    try {
      return await _dart(temp, root, cache);
    } catch (_) {
      temp.deleteSync(recursive: true);
      rethrow;
    }
  }

  static Future<Fixture> _dart(Directory temp, String root, String cache) async {
    final hottest = _compileHottest(temp);
    final sourceConfigFile = File(_hottestPackages);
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
      // Where the kernel finds the sources it writes into the project.
      'HOTTEST_ROOT': _hottestRoot,
    };
  }

  /// Source of `lib/runs.dart`, whose `recordRun` the fixture tests call to
  /// count how often each of them ran, see [runCounts].
  static const runsLibrary = '''
import 'dart:io';

void recordRun(String name) {
  File('runs.log').writeAsStringSync('\$name\\n', mode: FileMode.append, flush: true);
}
''';

  /// How often each test ran since the last call, by the name it recorded.
  Map<String, int> runCounts() {
    final log = File('$root/runs.log');
    final counts = <String, int>{};
    if (!log.existsSync()) {
      return counts;
    }
    for (final line in log.readAsLinesSync()) {
      if (line.isNotEmpty) {
        counts.update(line, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    log.deleteSync();
    return counts;
  }

  /// Runs hottest once with a JSON file reporter and parses every test
  /// outcome by name.
  Future<RunOutcome> run(List<String> args) async {
    final report = File('$root/report_${DateTime.now().microsecondsSinceEpoch}.json');
    final result = await Process.run(
      Platform.resolvedExecutable,
      ['--packages=$_hottestPackages', hottest, '--file-reporter=json:${report.path}', ...args],
      workingDirectory: root,
      environment: environment,
      // hottest prints UTF-8, like ⚠, which the code page of Windows garbles.
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    final outcomes = <String, ({String result, bool skipped})>{};
    final namesById = <int, String>{};
    if (report.existsSync()) {
      for (final line in report.readAsLinesSync()) {
        if (line.trim().isEmpty) {
          continue;
        }
        final event = jsonDecode(line) as Map<String, dynamic>;
        switch (event['type']) {
          case 'testStart':
            final test = event['test'] as Map<String, dynamic>;
            namesById[test['id'] as int] = test['name'] as String;
          case 'testDone':
            final name = namesById[event['testID'] as int]!;
            outcomes[name] = (result: event['result'] as String, skipped: event['skipped'] == true);
        }
      }
      report.deleteSync();
    }
    return RunOutcome(
      exitCode: result.exitCode,
      stdout: '${result.stdout}',
      stderr: '${result.stderr}',
      tests: outcomes,
    );
  }

  /// Starts `hottest --watch` with [args], killed at the end of the test.
  Future<WatchSession> watch(List<String> args) async {
    final process = await Process.start(
      Platform.resolvedExecutable,
      ['--packages=$_hottestPackages', hottest, '--watch', ...args],
      workingDirectory: root,
      environment: environment,
    );
    final session = WatchSession._(process);
    addTearDown(session._kill);
    return session;
  }
}

/// A test that passed, failed or was skipped, as the JSON reporter says.
const passed = (result: 'success', skipped: false);
const failed = (result: 'failure', skipped: false);
const skipped = (result: 'success', skipped: true);

class RunOutcome {
  RunOutcome({required this.exitCode, required this.stdout, required this.stderr, required this.tests});

  final int exitCode;
  final String stdout;
  final String stderr;
  final Map<String, ({String result, bool skipped})> tests;

  String get combined => 'exit=$exitCode\nstdout:\n$stdout\nstderr:\n$stderr';
}

/// A running `hottest --watch`, driven through stdin and stdout like a user
/// does in a terminal.
class WatchSession {
  WatchSession._(this._process) {
    void collect(String line) {
      _lines.add(line);
      _wake();
    }

    _process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(collect);
    _process.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen((line) => collect('stderr: $line'));
    unawaited(
      _process.exitCode.then((code) {
        _exitCode = code;
        _wake();
      }),
    );
  }

  final Process _process;
  final _lines = <String>[];
  int? _exitCode;

  /// Completes on the next line or the exit, while [next] waits for one.
  Completer<void>? _waiter;

  void _wake() {
    _waiter?.complete();
    _waiter = null;
  }

  /// Lines before this one were returned by [next] already.
  var _cursor = 0;

  String get log => _lines.join('\n');

  /// The next line that contains [pattern], after the last one this
  /// returned. Fails the test with the output so far when none comes.
  Future<String> next(Pattern pattern, {Duration timeout = const Duration(seconds: 90)}) async {
    final line = await nextOrNull(pattern, timeout: timeout);
    if (line == null) {
      fail('hottest --watch printed no line with $pattern (exit $_exitCode):\n$log');
    }
    return line;
  }

  /// Like [next], null when no such line comes within [timeout].
  Future<String?> nextOrNull(Pattern pattern, {required Duration timeout}) async {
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
        return null;
      }
      final waiter = _waiter = Completer<void>();
      final timer = Timer(left, _wake);
      await waiter.future;
      timer.cancel();
    }
  }

  /// The summary line of a run with [passed] passed and [failed] failed
  /// tests: `✗ 1 failed  ✓ 1 passed  in 12ms on 1 workers  (filter: all)`.
  Future<String> nextSummary({required int passed, int failed = 0}) {
    final failures = failed == 0 ? '' : '✗ $failed failed  ';
    return next(RegExp('^$failures✓ $passed passed .*\\(filter: '));
  }

  /// Types [line] and presses enter.
  void send(String line) => _process.stdin.writeln(line);

  /// Quits with `q` and returns the exit code.
  Future<int> quit() {
    send('q');
    return _process.exitCode.timeout(
      const Duration(seconds: 30),
      onTimeout: () => fail('hottest --watch did not quit:\n$log'),
    );
  }

  void _kill() {
    if (_exitCode == null) {
      _process.kill(ProcessSignal.sigkill);
    }
  }
}
