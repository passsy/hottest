@Timeout.factor(4)
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/report/failure_logs.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';

void main() {
  group('FailureLogs', () {
    late Directory temp;
    late FailureLogs logs;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('hottest_failure_logs_');
      logs = FailureLogs(directory: '${temp.path}/failures', now: () => DateTime.utc(2026, 12, 24, 22));
    });

    tearDown(() {
      if (temp.existsSync()) {
        temp.deleteSync(recursive: true);
      }
    });

    test('writes failure and separate recheck file, and clears both on pass', () {
      logs.clearAll();
      final dir = Directory('${temp.path}/failures');
      expect(dir.existsSync(), isTrue);
      expect(dir.listSync(), isEmpty);

      final failPath = logs.writeFailure(
        fullName: "test/foo_test.dart group doesn't crash",
        result: TestResult(
          42,
          ['Bad state: boom\n#0 main (test/foo_test.dart:10)'],
          'printed line 1\nprinted line 2',
          worker: const WorkerId(3),
        ),
        isolation: Isolation.file,
        flutter: false,
      );
      expect(failPath, endsWith('.log'));
      expect(failPath, isNot(endsWith('.recheck.log')));

      final failContent = File(failPath).readAsStringSync();
      expect(failContent, contains('Test:      test/foo_test.dart "group doesn\'t crash"'));
      expect(failContent, contains('Status:    FAILED'));
      expect(failContent, contains('Duration:  42ms'));
      expect(failContent, contains('Worker:    3'));
      expect(failContent, contains("Rerun:     hottest test/foo_test.dart -n 'group doesn'\\''t crash'"));
      expect(failContent, contains('Bad state: boom'));
      expect(failContent, contains('printed line 1\nprinted line 2'));

      final recheckPath = logs.writeRecheck(
        fullName: "test/foo_test.dart group doesn't crash",
        retry: TestResult(15, const [], 'recheck stdout'),
        flutter: false,
        becameFlaky: true,
        passedAlone: false,
        diagnosis: 'It failed as the first test of its file, and passed on a rerun in a fresh isolate.',
      );
      expect(recheckPath, endsWith('.recheck.log'));
      expect(recheckPath, isNot(failPath));
      expect(dir.listSync(), hasLength(2));

      final recheckContent = File(recheckPath).readAsStringSync();
      expect(recheckContent, contains('Status:    FLAKY (passed on recheck)'));
      expect(recheckContent, contains('Original:  $failPath'));
      expect(recheckContent, contains('--- Diagnosis ---'));
      expect(recheckContent, contains('recheck stdout'));

      // Writing a fresh failure removes any stale recheck file from earlier runs.
      logs.writeFailure(
        fullName: "test/foo_test.dart group doesn't crash",
        result: TestResult(10, ['second error'], null),
        isolation: Isolation.file,
        flutter: false,
      );
      expect(File(recheckPath).existsSync(), isFalse);
      expect(dir.listSync(), hasLength(1));

      // Clearing the test leaves the folder empty.
      logs.clearTest("test/foo_test.dart group doesn't crash");
      expect(dir.listSync(), isEmpty);
    });

    test('gives distinct files to tests with similar punctuation and prunes removed tests', () {
      final first = logs.writeFailure(
        fullName: 'test/a_test.dart foo (1)',
        result: TestResult(1, ['err 1'], null),
        isolation: Isolation.test,
        flutter: false,
      );
      final second = logs.writeFailure(
        fullName: 'test/a_test.dart foo [1]',
        result: TestResult(1, ['err 2'], null),
        isolation: Isolation.test,
        flutter: false,
      );
      expect(first, isNot(second));
      expect(File(first).existsSync(), isTrue);
      expect(File(second).existsSync(), isTrue);

      // Keeping only the first test deletes the second's failure log.
      logs.retainTests(['test/a_test.dart foo (1)']);
      expect(File(first).existsSync(), isTrue);
      expect(File(second).existsSync(), isFalse);

      // Removing all tests empties the folder.
      logs.retainTests(const []);
      expect(Directory('${temp.path}/failures').listSync(), isEmpty);
    });

    test('writes and clears tearDownAll failure and crash logs', () {
      final failPath = logs.writeTearDownFailure(testFile: 'test/a_test.dart', errors: ['tearDown boom']);
      expect(File(failPath).readAsStringSync(), contains('tearDown boom'));

      final crashPath = logs.writeTearDownCrash(
        testFile: 'test/b_test.dart',
        crashes: [(file: 'test/b_test.dart', exitCode: 139, log: 'segfault log')],
      );
      expect(File(crashPath).readAsStringSync(), contains('WORKER CRASHED (exit code 139)'));
      expect(File(crashPath).readAsStringSync(), contains('segfault log'));

      logs
        ..clearTearDown('test/a_test.dart')
        ..clearTearDown('test/b_test.dart');
      expect(Directory('${temp.path}/failures').listSync(), isEmpty);
    });
  });

  group('LiveProgress failure links', () {
    test('prints only test label and log path above live view, never inline error body', () {
      final sink = _BufferSink();
      final progress = LiveProgress(sink, workers: 1);
      progress
        ..queued(const PoolId(0), 1, const Duration(milliseconds: 10), 1)
        ..started(const WorkerId(0), 'test/a_test.dart', 'fails')
        ..finished(
          const WorkerId(0),
          'test/a_test.dart',
          'fails',
          TestOutcome.failed,
          const Duration(milliseconds: 12),
          pool: const PoolId(0),
          expected: Duration.zero,
          errors: ['SECRET_ERROR_BODY_SHOULD_NOT_APPEAR'],
          failureLog: 'build/hottest/failures/test_a_test__fails_123456.log',
        )
        ..rechecked(
          'test/a_test.dart',
          'fails',
          status: 'flaky',
          took: const Duration(milliseconds: 8),
          flaky: true,
          failureLog: 'build/hottest/failures/test_a_test__fails_123456.recheck.log',
        )
        ..done();

      final plain = _stripAnsi(sink.text);
      expect(plain, contains('✗ test/a_test.dart "fails" (12ms)'));
      expect(plain, contains('build/hottest/failures/test_a_test__fails_123456.log'));
      expect(plain, contains('⚠ flaky test/a_test.dart "fails" (8ms)'));
      expect(plain, contains('build/hottest/failures/test_a_test__fails_123456.recheck.log'));
      expect(plain, isNot(contains('SECRET_ERROR_BODY_SHOULD_NOT_APPEAR')));
    });
  });

  test('in a pipe, a run prints each failure once and links its log', () async {
    final fixture = await Fixture.dart('hottest_short_log_');
    addTearDown(fixture.dispose);
    fixture.write('test/fail_test.dart', '''
import 'package:test/test.dart';
void main() {
  test('passes', () {});
  test('breaks', () => expect(1, 2));
}
''');
    Future<ProcessResult> run(List<String> args, {Map<String, String> ci = const {}}) => Process.run(
      Platform.resolvedExecutable,
      ['--packages=${File('.dart_tool/package_config.json').absolute.path}', fixture.hottest, ...args],
      workingDirectory: fixture.root,
      // The parent can have CI, which gets the long log.
      environment: {
        ...{...fixture.environment}..remove('CI'),
        ...ci,
      },
      includeParentEnvironment: false,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );

    final result = await run([]);
    expect(result.exitCode, 1, reason: '${result.stderr}');
    final lines = '${result.stdout}'.trimRight().split('\n').map((it) => it.trimRight()).toList();
    // Steps and counts only when they take long, as on a busy machine.
    final failure = lines.indexWhere((it) => it.startsWith('✗ test/'));
    expect(failure, isNot(-1), reason: '${result.stdout}');
    expect(lines.skip(failure), [
      matches(r'^✗ test/fail_test\.dart:4 "breaks" \(.+\)$'),
      startsWith('  build/hottest/failures/test_fail_test__breaks_'),
      matches('^✗ 1 failed  ✓ 1 passed  in .+ on 1 workers\$'),
    ]);
    expect(File('${fixture.root}/${lines[failure + 1].trim()}').readAsStringSync(), contains('Expected: <2>'));

    for (final long in [
      await run(['--live=log']),
      await run([], ci: {'CI': 'true'}),
    ]) {
      expect(long.stdout, allOf(contains('sum of test time'), contains('Expected: <2>')));
    }

    // They would share a log file, which the passing one deletes.
    fixture.write('test/fail_test.dart', '''
import 'package:test/test.dart';
void main() {
  test('same', () => fail('the first'));
  test('same', () => fail('the second'));
  test('same', () {});
}
''');
    for (final isolation in ['file', 'test']) {
      final same = await run(['--isolation=$isolation']);
      expect(same.stdout, allOf(contains('  the first'), contains('  the second')));
      expect(same.stdout, isNot(contains(RegExp(r'^  build/hottest/failures/\S+(?<!recheck)\.log', multiLine: true))));
    }
  });

  test('in a pipe, a run next to another one keeps its logs and prints the errors', () async {
    final fixture = await Fixture.dart('hottest_overlap_');
    addTearDown(fixture.dispose);
    fixture.write('test/fail_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';
void main() {
  test('breaks', () => expect(1, 2));
  test('waits', () async {
    while (!File('go').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  });
}
''');
    Future<Process> start(List<String> args) => Process.start(
      Platform.resolvedExecutable,
      [
        '--packages=${File('.dart_tool/package_config.json').absolute.path}',
        fixture.hottest,
        '--workers=1',
        '--isolation=test',
        ...args,
      ],
      workingDirectory: fixture.root,
      environment: {...fixture.environment}..remove('CI'),
      includeParentEnvironment: false,
    );

    final first = await start([]);
    addTearDown(first.kill);
    unawaited(first.stderr.drain<void>());
    final path = Completer<String>();
    final firstEnded = first.stdout.transform(utf8.decoder).transform(const LineSplitter()).forEach((line) {
      if (line.startsWith('  build/hottest/failures/')) {
        path.complete(line.trim());
      }
    });
    final log = File('${fixture.root}/${await path.future}');

    final second = await start(['--name=breaks']);
    addTearDown(second.kill);
    unawaited(second.stderr.drain<void>());
    final output = await second.stdout.transform(utf8.decoder).join();
    expect(output, allOf(contains('Expected: <2>'), isNot(contains('build/hottest/failures/'))));
    expect(log.readAsStringSync(), contains('Expected: <2>'));

    fixture.write('go', '');
    await firstEnded;
    expect(await first.exitCode, 1);
    expect(log.existsSync(), isTrue);
  });

  group('Interactive TTY end-to-end', () {
    test('writes failure + recheck logs, skips post-run dump, and empties folder on fix in --watch', () async {
      final fixture = await Fixture.dart('hottest_tty_failures_');
      addTearDown(fixture.dispose);
      fixture
        ..write('test/ok_test.dart', '''
import 'package:test/test.dart';
void main() => test('passes', () => expect(1, 1));
''')
        ..write('test/flaky_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';
void main() => test('flaky once', () {
  final marker = File('build/flaky_marker');
  if (!marker.existsSync()) {
    marker.createSync(recursive: true);
    print('FLAKY_STDOUT_MARKER');
    throw StateError('FLAKY_ERROR_MARKER');
  }
  print('FLAKY_RECHECK_STDOUT');
});
''')
        ..write('test/fail_test.dart', '''
import 'package:test/test.dart';
void main() => test('breaks', () {
  print('FAIL_STDOUT_MARKER');
  throw StateError('FAIL_ERROR_MARKER');
});
''');

      // 1. Single interactive run via pseudo-TTY.
      final env = Map<String, String>.from(fixture.environment)..remove('CI');
      env['TERM'] = 'xterm-256color';
      final runResult = await _runInPty(
        [
          Platform.resolvedExecutable,
          '--packages=${File('.dart_tool/package_config.json').absolute.path}',
          fixture.hottest,
          '--workers=1',
        ],
        workingDirectory: fixture.root,
        environment: env,
      );
      expect(runResult.exitCode, 1, reason: runResult.output);
      final plain = _stripAnsi(runResult.output);
      expect(plain, contains('test/fail_test.dart "breaks"'));
      expect(plain, contains('build/hottest/failures/'));
      expect(plain, contains('.recheck.log'));
      // Error details live in the log files, not dumped after the run.
      expect(plain, isNot(contains('FAIL_ERROR_MARKER')));
      expect(plain, isNot(contains('FAIL_STDOUT_MARKER')));
      expect(plain, isNot(contains('FLAKY_ERROR_MARKER')));

      final failuresDir = Directory('${fixture.root}/build/hottest/failures');
      expect(failuresDir.existsSync(), isTrue);
      final logFiles = failuresDir.listSync().whereType<File>().toList();
      // Both fail_test and flaky_test have a primary .log AND a .recheck.log.
      expect(
        logFiles.where((f) => f.path.endsWith('.recheck.log')),
        hasLength(2),
        reason: '${logFiles.map((f) => f.path)}',
      );
      expect(logFiles.where((f) => f.path.endsWith('.log') && !f.path.endsWith('.recheck.log')), hasLength(2));

      final failLog = logFiles.singleWhere((f) => f.path.contains('fail_test') && !f.path.endsWith('.recheck.log'));
      expect(failLog.readAsStringSync(), allOf(contains('FAIL_ERROR_MARKER'), contains('FAIL_STDOUT_MARKER')));
      final failRecheck = logFiles.singleWhere((f) => f.path.contains('fail_test') && f.path.endsWith('.recheck.log'));
      expect(
        failRecheck.readAsStringSync(),
        allOf(contains('FAILED ON RECHECK'), contains('FAIL_ERROR_MARKER'), contains('FAIL_STDOUT_MARKER')),
      );
      final flakyRecheck = logFiles.singleWhere(
        (f) => f.path.contains('flaky_test') && f.path.endsWith('.recheck.log'),
      );
      expect(
        flakyRecheck.readAsStringSync(),
        allOf(contains('FLAKY (passed on recheck)'), contains('Original:  build/hottest/failures/')),
      );

      // 2. Interactive --watch: fixing fail_test clears build/hottest/failures/.
      fixture.delete('test/flaky_test.dart');
      final watch = await _startWatchInPty(
        [
          Platform.resolvedExecutable,
          '--packages=${File('.dart_tool/package_config.json').absolute.path}',
          fixture.hottest,
          '--watch',
          '--workers=1',
          '--isolation=test',
        ],
        workingDirectory: fixture.root,
        environment: env,
      );
      addTearDown(watch.kill);

      await watch.waitFor('Watching fixture (');
      expect(failuresDir.listSync().whereType<File>(), hasLength(1), reason: watch.plain);
      expect(watch.plain, isNot(contains('FAIL_ERROR_MARKER')));

      // Fix fail_test.dart: once it passes, the failures folder becomes empty.
      fixture.write('test/fail_test.dart', '''
import 'package:test/test.dart';
void main() => test('breaks', () => expect(2, 2));
''');
      await watch.waitFor('fail_test.dart changed (compiled');
      await watch.waitFor('(1 of 2 test files)');
      expect(failuresDir.listSync().whereType<File>(), isEmpty, reason: watch.plain);
      // The prompt of the first round was erased before the second one.
      expect(watch.raw, matches(RegExp(r'Watching fixture[^\n]*\r?\n\r\x1B\[2A\x1B\[J')));

      await watch.waitFor('Watching fixture (');
      expect(await watch.interrupt(), 130, reason: watch.plain);
      expect(watch.raw, endsWith('A\x1B[J'), reason: 'the prompt is gone');
    }, testOn: 'posix');
  });
}

String _stripAnsi(String input) => input.replaceAll(RegExp(r'\x1B\[[0-9;?]*[A-Za-z]'), '');

const _ptyHelper = '''
import fcntl, os, pty, select, struct, subprocess, sys, termios

m, s = pty.openpty()
fcntl.ioctl(s, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
def control():
    # Ctrl+C only interrupts the processes of a controlling terminal.
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
p = subprocess.Popen(sys.argv[1:], stdin=s, stdout=s, stderr=s, close_fds=True, preexec_fn=control)
os.close(s)
stdin_fd = sys.stdin.fileno()
stdin_open = True
while True:
    rlist = [m] + ([stdin_fd] if stdin_open else [])
    ready, _, _ = select.select(rlist, [], [], 0.05)
    if m in ready:
        try:
            data = os.read(m, 4096)
        except OSError:
            data = b""
        if not data:
            break
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()
    if stdin_open and stdin_fd in ready:
        data = os.read(stdin_fd, 4096)
        if not data:
            stdin_open = False
        else:
            os.write(m, data)
    if p.poll() is not None and not ready:
        try:
            while True:
                r, _, _ = select.select([m], [], [], 0.05)
                if not r:
                    break
                data = os.read(m, 4096)
                if not data:
                    break
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()
        except OSError:
            pass
        break
os.close(m)
sys.exit(p.wait())
''';

Future<({int exitCode, String output})> _runInPty(
  List<String> command, {
  required String workingDirectory,
  required Map<String, String> environment,
}) async {
  final result = await Process.run(
    'python3',
    ['-c', _ptyHelper, ...command],
    workingDirectory: workingDirectory,
    // [environment] leaves out CI, which the parent can have.
    environment: environment,
    includeParentEnvironment: false,
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  return (exitCode: result.exitCode, output: '${result.stdout}${result.stderr}');
}

Future<_PtySession> _startWatchInPty(
  List<String> command, {
  required String workingDirectory,
  required Map<String, String> environment,
}) async {
  final process = await Process.start(
    'python3',
    ['-c', _ptyHelper, ...command],
    workingDirectory: workingDirectory,
    environment: environment,
    includeParentEnvironment: false,
  );
  return _PtySession(process);
}

class _PtySession {
  _PtySession(this._process) {
    _process.stdin.done.ignore();
    void collect(String chunk) {
      _buffer.write(chunk);
      _wake();
    }

    _process.stdout.transform(utf8.decoder).listen(collect);
    _process.stderr.transform(utf8.decoder).listen(collect);
    unawaited(
      _process.exitCode.then((code) {
        _exitCode = code;
        _wake();
      }),
    );
  }

  final Process _process;
  final _buffer = StringBuffer();
  int? _exitCode;
  Completer<void>? _waiter;
  var _cursor = 0;

  String get raw => _buffer.toString();

  String get plain => _stripAnsi(_buffer.toString());

  void _wake() {
    _waiter?.complete();
    _waiter = null;
  }

  Future<void> waitFor(String needle, {Duration timeout = const Duration(seconds: 60)}) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final text = plain;
      final index = text.indexOf(needle, _cursor);
      if (index >= 0) {
        _cursor = index + needle.length;
        return;
      }
      final left = deadline.difference(DateTime.now());
      if (left.isNegative || _exitCode != null) {
        fail('PTY process did not print "$needle" (exit $_exitCode):\n$text');
      }
      final waiter = _waiter = Completer<void>();
      final timer = Timer(left, _wake);
      await waiter.future;
      timer.cancel();
    }
  }

  /// Presses Ctrl+C once.
  Future<int> interrupt() {
    _process.stdin.write('\x03');
    return _process.exitCode.timeout(const Duration(seconds: 20));
  }

  Future<void> kill() async {
    if (_exitCode != null) return;
    _process.kill(ProcessSignal.sigkill);
    await _process.exitCode;
  }
}

class _BufferSink implements IOSink {
  final _buffer = StringBuffer();
  String get text => _buffer.toString();

  @override
  void write(Object? object) => _buffer.write(object ?? '');

  @override
  void writeln([Object? object = '']) => _buffer.writeln(object ?? '');

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) => _buffer.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _buffer.writeCharCode(charCode);

  @override
  void add(List<int> data) => _buffer.write(utf8.decode(data));

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<dynamic> addStream(Stream<List<int>> stream) async {}

  @override
  Future<dynamic> close() async {}

  @override
  Future<dynamic> get done async {}

  @override
  Encoding get encoding => utf8;

  @override
  set encoding(Encoding value) {}

  @override
  Future<dynamic> flush() async {}
}
