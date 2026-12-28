@Timeout.factor(4)
library;

import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/run/process_tree.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';

void main() {
  test('kills what a process started, also further down', () async {
    final d = Directory.systemTemp.createTempSync('hottest_tree_');
    addTearDown(() => d.deleteSync(recursive: true));
    // Each prints its pid and starts the next one.
    final script = File('${d.path}/chain.dart')
      ..writeAsStringSync("""
import 'dart:io';
Future<void> main(List<String> args) async {
  print(pid);
  if (args.first != '0') {
    final left = (int.parse(args.first) - 1).toString();
    await Process.start(Platform.resolvedExecutable, [Platform.script.toFilePath(), left], mode: ProcessStartMode.inheritStdio);
  }
  sleep(const Duration(minutes: 5));
}
""");
    final process = await Process.start(Platform.resolvedExecutable, [script.path, '2']);
    final pids = <int>[];
    _killAfterwards(pids);
    final lines = process.stdout.transform(utf8.decoder).transform(const LineSplitter()).take(3);
    await for (final line in lines) {
      pids.add(int.parse(line));
    }
    expect(pids.every(isProcessRunning), isTrue);

    await killTrees([process]);
    await process.exitCode;
    await _expectGone(pids);
  });

  test('does nothing for a process that exited, its pid can belong to another one', () async {
    final process = await Process.start('sh', ['-c', 'exit 0']);
    await process.exitCode;
    await killTrees([process]);
  }, testOn: 'posix');

  test('leaves a detached process alone', () async {
    final process = await _startDart(r'''
import 'dart:io';
Future<void> main() async {
  final detached = await Process.start('sleep', ['60'], mode: ProcessStartMode.detached);
  final child = await Process.start('sleep', ['60']);
  print('${detached.pid} ${child.pid}');
  sleep(const Duration(minutes: 1));
}
''');
    final line = await process.stdout.transform(utf8.decoder).transform(const LineSplitter()).first;
    final [detached, child] = line.split(' ').map(int.parse).toList();
    _killAfterwards([process.pid, detached, child]);

    await killTrees([process]);
    await _expectGone([process.pid, child]);
    expect(isProcessRunning(detached), isTrue);
  }, testOn: 'posix');

  test('finds descendants, without detached ones and what those started', () {
    ProcessInfo info(int parent, {bool isDetached = false}) => (parent: parent, isDetached: isDetached, started: '');
    final processes = {
      1: info(0, isDetached: true),
      10: info(1),
      11: info(10),
      12: info(11),
      13: info(10, isDetached: true),
      14: info(13),
      20: info(1),
    };
    expect(descendantsOf({10}, processes), {11, 12});
  });

  test('reads /proc/[pid]/stat with any name', () {
    String stat(String name, {int session = 5}) =>
        '42 ($name) S 7 6 $session 0 -1 4194304 1 2 3 4 5 6 7 8 20 0 1 0 98765 1000 200';
    expect(parseProcStat(42, stat('sh')), (parent: 7, isDetached: false, started: '98765'));
    expect(parseProcStat(42, stat('a) R 1 (b c')), (parent: 7, isDetached: false, started: '98765'));
    expect(parseProcStat(42, stat('sh', session: 42))?.isDetached, isTrue);
    expect(parseProcStat(42, ''), isNull);
    expect(parseProcStat(42, '42 (sh) S 7'), isNull);
  });

  test('reads ps and skips lines it does not know', () {
    expect(
      parsePs('    1     0 Ss   Mon Dec 28 09:00:00 2026\n  42     7 S+   Mon Dec 28 10:00:00 2026\nps: broken\n'),
      {
        1: (parent: 0, isDetached: true, started: 'Mon Dec 28 09:00:00 2026'),
        42: (parent: 7, isDetached: false, started: 'Mon Dec 28 10:00:00 2026'),
      },
    );
  });

  for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    test('$signal ends --watch with a blocked worker and what its test started', () async {
      final (watch, pids) = await _watchBlocked();
      expect(await watch.signal(signal), signal == ProcessSignal.sigint ? 130 : 143, reason: watch.log);
      expect(watch.log, endsWith('  stopped: 0 of 1 tests passed, 1 did not run to the end'));
      await _expectGone(pids);
    }, testOn: 'posix');
  }

  test('--watch ends with its workers once nobody reads its output', () async {
    final (watch, pids) = await _watchBlocked();
    await watch.closeOutput();
    // Prints that the run is interrupted.
    watch.send('');
    expect(await watch.exitCode, 141, reason: watch.log);
    expect(watch.log, isNot(contains('Broken pipe')));
    await _expectGone(pids);
  }, testOn: 'posix');

  test('Ctrl+C in a terminal, which interrupts the worker too, reports no failure', () async {
    final (watch, pids) = await _watchBlocked();
    for (final pid in pids) {
      Process.killPid(pid, ProcessSignal.sigint);
    }
    // hottest can notice the exit of the worker first.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await watch.signal(ProcessSignal.sigint), 130, reason: watch.log);
    expect(watch.log, isNot(contains('exited with')));
    await _expectGone(pids);
  }, testOn: 'posix');

  test('Ctrl+C in the first compile of --watch, which ends the compiler first, reports no error', () async {
    final fixture = await Fixture.dart('hottest_kill_');
    addTearDown(fixture.dispose);
    fixture.write('test/a_test.dart', "import 'package:test/test.dart'; void main() => test('a', () {});");
    final watch = await fixture.watch(['--workers=1']);
    final compiler = await _childOf(watch.pid, 'frontend_server');
    Process.killPid(compiler, ProcessSignal.sigint);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await watch.signal(ProcessSignal.sigint), 130, reason: watch.log);
    expect(watch.log, isNot(contains('exited with')));
  }, testOn: 'posix');
}

/// Waits until [parent] started a process with [name] in its command line.
Future<int> _childOf(int parent, String name) async {
  final waited = Stopwatch()..start();
  while (waited.elapsed < const Duration(seconds: 30)) {
    final ps = Process.runSync('ps', ['-axo', 'pid=,ppid=,args=']).stdout as String;
    for (final line in ps.split('\n').where((it) => it.contains(name))) {
      final [pid, ppid, ...] = line.trim().split(RegExp(r'\s+'));
      if (ppid == '$parent') {
        return int.parse(pid);
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('$parent started no $name');
}

Future<Process> _startDart(String source) {
  final d = Directory.systemTemp.createTempSync('hottest_tree_');
  addTearDown(() => d.deleteSync(recursive: true));
  final script = File('${d.path}/main.dart')..writeAsStringSync(source);
  return Process.start(Platform.resolvedExecutable, [script.path]);
}

/// Runs --watch until its only test waits for a process that waits for
/// another one, and returns the pids of the worker and of those two.
Future<(WatchSession, List<int>)> _watchBlocked() async {
  final fixture = await Fixture.dart('hottest_kill_');
  addTearDown(fixture.dispose);
  fixture.write('test/blocks_test.dart', r'''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('blocks', () => Process.runSync('sh', ['-c', r'W=$PPID sh -c "echo \$W \$PPID \$\$ > pids.tmp; mv pids.tmp pids; exec sleep 300"; true']));
''');
  final watch = await fixture.watch(['--workers=1']);
  final file = File('${fixture.root}/pids');
  final waited = Stopwatch()..start();
  while (!file.existsSync()) {
    if (waited.elapsed > const Duration(seconds: 90)) {
      fail('The test did not start:\n${watch.log}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  final pids = file.readAsStringSync().trim().split(' ').map(int.parse).toList();
  expect(pids, hasLength(3));
  _killAfterwards(pids);
  return (watch, pids);
}

/// So a failed test leaves none of [pids] behind.
void _killAfterwards(List<int> pids) {
  addTearDown(() {
    for (final pid in pids.where(isProcessRunning)) {
      Process.killPid(pid, ProcessSignal.sigkill);
    }
  });
}

Future<void> _expectGone(List<int> pids) async {
  final waited = Stopwatch()..start();
  while (pids.any(isProcessRunning) && waited.elapsed < const Duration(seconds: 5)) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  expect(pids.where(isProcessRunning), isEmpty);
}
