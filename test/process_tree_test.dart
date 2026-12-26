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
    final pids = await process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .take(3)
        .map(int.parse)
        .toList();
    expect(pids.every(_isRunning), isTrue);

    await killTrees([process.pid]);
    await process.exitCode;
    await _expectGone(pids);
  });

  for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    test('$signal ends --watch with a blocked worker and what its test started', () async {
      final fixture = await Fixture.dart('hottest_kill_');
      addTearDown(fixture.dispose);
      fixture.write('test/blocks_test.dart', r'''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('blocks', () => Process.runSync('sh', ['-c', r'echo $PPID $$ > pids.tmp; mv pids.tmp pids; sleep 300; true']));
''');
      final watch = await fixture.watch(['--workers=1']);
      final file = File('${fixture.root}/pids');
      while (!file.existsSync()) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final pids = file.readAsStringSync().trim().split(' ').map(int.parse).toList();
      expect(await watch.signal(signal), signal == ProcessSignal.sigint ? 130 : 143, reason: watch.log);
      await _expectGone(pids);
    }, testOn: 'posix');
  }
}

/// Not for a zombie, which nobody waited for yet.
bool _isRunning(int pid) {
  if (Platform.isWindows) {
    return (Process.runSync('tasklist', ['/FI', 'PID eq $pid', '/NH']).stdout as String).contains(' $pid ');
  }
  final state = Process.runSync('ps', ['-o', 'stat=', '-p', '$pid']).stdout as String;
  return state.trim().isNotEmpty && !state.trim().startsWith('Z');
}

Future<void> _expectGone(List<int> pids) async {
  final waited = Stopwatch()..start();
  while (pids.any(_isRunning) && waited.elapsed < const Duration(seconds: 5)) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  expect(pids.where(_isRunning), isEmpty);
}
