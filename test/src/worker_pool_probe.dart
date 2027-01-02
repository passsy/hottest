import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/coverage.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/report/failure_logs.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/worker_scaler.dart';
import 'package:test/test.dart';

import 'e2e.dart';

void main() {
  test('a worker reads an initial shard larger than 128 KiB from stdin', () async {
    const files = ['test/omitted_test.dart', 'test/selected_test.dart'];
    for (final file in files) {
      (File(file)..createSync(recursive: true)).writeAsStringSync('''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  if (Platform.environment.containsKey('HOTTEST_FILES')) {
    throw StateError('The file list was passed in the environment');
  }
  test('works', () {});
}
''');
    }
    final sdk = Sdk.dart(dartSdkOfHottest());
    final options = Options.parse([]);
    final dill = File('build/hottest/large_shard.dill');
    final compiled = await compileTestFiles(sdk, dill, options, files, entry: File('build/hottest/entry.dart'));
    await compiled.compiler.quit();
    // Only the last path matches an import. Dropping the list would declare
    // both files, and truncating it would miss the selected file.
    final shard = {for (var i = 0; i < 4000; i++) 'test/features/large suite/über/feature_${i}_test.dart', files.last};
    final worker = await Worker.start(const WorkerId(0), sdk, dill, options, shard);
    addTearDown(worker.exit);
    final declared = await worker.ready;
    expect(declared.tests.map((test) => test.name), ['${files.last} works']);
    final more = await worker.declare({files.first});
    expect(more.tests.map((test) => test.name), unorderedEquals([for (final file in files) '$file works']));
  });

  test('a killed worker takes the process its blocked test waits for with it', () async {
    const file = 'test/blocks_test.dart';
    File('sleeps.dart').writeAsStringSync('''
import 'dart:io';

void main() {
  File('sleeps.tmp')
    ..writeAsStringSync('\$pid')
    ..renameSync('sleeps');
  while (!File('stop').existsSync()) {
    sleep(const Duration(milliseconds: 50));
  }
}
''');
    (File(file)..createSync(recursive: true)).writeAsStringSync('''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('blocks', () => Process.runSync(Platform.resolvedExecutable, ['sleeps.dart']));
''');
    // Ends the process when the kill missed it.
    addTearDown(() => File('stop').createSync());
    final sdk = Sdk.dart(dartSdkOfHottest());
    final options = Options.parse([]);
    final dill = File('build/hottest/blocks.dill');
    final compiled = await compileTestFiles(sdk, dill, options, [file], entry: File('build/hottest/entry.dart'));
    await compiled.compiler.quit();
    final worker = await Worker.start(const WorkerId(0), sdk, dill, options, {file});
    addTearDown(worker.kill);
    final declared = await worker.ready;
    final address = '0 0 $file\t${jsonEncode(declared.tests.single.name)}';
    unawaited(worker.runBatch([address]).single);
    while (!File('sleeps').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    final sleeps = int.parse(File('sleeps').readAsStringSync());
    expect(isProcessRunning(sleeps), isTrue);

    await worker.kill();
    final waited = Stopwatch()..start();
    while (isProcessRunning(sleeps) && waited.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(isProcessRunning(sleeps), isFalse);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('an idle file worker tears down and exits while another slot still owns queued tests', () async {
    const files = ['test/short_test.dart', 'test/long_test.dart'];
    (File(files.first)..createSync(recursive: true)).writeAsStringSync('''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  tearDownAll(() => File('short_closed').createSync());
  test('short', () {});
}
''');
    File(files.last).writeAsStringSync('''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  test('blocked', () async {
    File('blocked').createSync();
    while (!File('resume').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  });
  test('still queued', () {});
}
''');
    final sdk = Sdk.dart(dartSdkOfHottest());
    final options = Options.parse(['--workers=2']);
    final dill = File('build/hottest/tail.dill');
    final compiled = await compileTestFiles(sdk, dill, options, files, entry: File('build/hottest/entry.dart'));
    await compiled.compiler.quit();
    final pool = WorkerPool(sdk, dill, options, files);
    addTearDown(pool.exit);
    final names = await pool.start();
    expect(pool.liveWorkerPids, hasLength(2));
    final results = pool.runAll(names, null);
    try {
      final clock = Stopwatch()..start();
      while (!File('blocked').existsSync() || pool.liveWorkerPids.length != 1) {
        if (clock.elapsed > const Duration(seconds: 10)) fail('Idle worker still alive: ${pool.liveWorkerPids}');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(File('short_closed').existsSync(), isTrue);
    } finally {
      File('resume').createSync();
      final completed = await results;
      expect(completed, hasLength(3));
      expect(completed.values.every((result) => result.passed), isTrue);
    }
  });

  test('worker pool lifecycle', () async {
    final files = [for (var index = 0; index < 8; index++) 'test/pool/file_${index}_test.dart'];
    (File('lib/work.dart')..createSync(recursive: true)).writeAsStringSync(
      List.generate(files.length, (index) => 'int work$index() => $index;').join('\n'),
    );
    for (final (index, file) in files.indexed) {
      (File(file)..createSync(recursive: true)).writeAsStringSync('''
import 'dart:io';
import 'package:fixture/work.dart';
import 'package:test/test.dart';

Future<void> waitFor(String gate) async {
  while (!File(gate).existsSync() && !File('finish').existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> main() async {
  File('declaring').createSync();
  await waitFor('ready');
  tearDownAll(() => File('closed_$index').createSync());
  test('work $index', () async {
    expect(work$index(), $index);
    File('running_${index}_\$pid').createSync();
    await waitFor('release_$index');
  });
}
''');
    }
    final sdk = Sdk.dart(dartSdkOfHottest());
    final options = Options.parse(['--workers=1', '--coverage']);
    await writeEntry(files, sdk: sdk, entry: File('build/hottest/entry.dart'));
    final wrapper = File('build/hottest/probe.dart')
      ..writeAsStringSync('''
import 'dart:io';
import 'entry.dart' as entry;

Future<void> main(List<String> args, [Object? message]) async {
  if (File('block_start').existsSync()) {
    File('pending').createSync();
    while (File('block_start').existsSync() && !File('finish').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    exit(3);
  }
  await entry.main(args, message);
}
''');
    final dill = File('build/hottest/pool.dill');
    final compiler = await FrontendServer.start(sdk, dill, options);
    try {
      await compiler.compile(wrapper);
    } finally {
      await compiler.quit();
    }
    final decisions = StreamController<ScaleDecision>.broadcast(sync: true);
    final pool = WorkerPool(sdk, dill, options, files, scaleDecisions: decisions.stream);
    addTearDown(() async {
      File('finish').createSync();
      await pool.exit();
      await decisions.close();
    });
    Future<void> waitUntil(bool Function() condition) async {
      final clock = Stopwatch()..start();
      while (!condition()) {
        if (clock.elapsed > const Duration(seconds: 15)) {
          fail('Timed out waiting for workers: ${pool.liveWorkerPids}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    final pending = pool.start();
    await waitUntil(File('declaring').existsSync);
    if (Platform.isWindows) {
      expect(pool.liveWorkerPids, isEmpty);
    }
    File('ready').createSync();
    final names = await pending;
    final original = pool.liveWorkerPids.single;
    final results = pool.runAll(names, null);
    final seen = <int>{};
    Future<({int index, int pid})> nextWorker() async {
      // Windows can expose a renamed file before its handle allows reads.
      // Identify the worker by the marker name without opening the file.
      final marker = RegExp(r'^running_(\d+)_(\d+)$');
      ({int index, int pid})? next;
      await waitUntil(() {
        for (final entry in Directory.current.listSync()) {
          final match = marker.firstMatch(entry.uri.pathSegments.last);
          if (match == null) {
            continue;
          }
          final index = int.parse(match[1]!);
          if (seen.add(index)) {
            next = (index: index, pid: int.parse(match[2]!));
            return true;
          }
        }
        return false;
      });
      return next!;
    }

    final first = await nextWorker();
    expect(first.pid, original.pid);
    File('block_start').createSync();
    decisions.add((delta: 1, retireParked: false));
    await waitUntil(File('pending').existsSync);
    decisions.add((delta: -1, retireParked: true));
    File('release_${first.index}').createSync();
    final survivor = await nextWorker();
    expect(survivor.pid, first.pid);
    File('block_start').deleteSync();
    await waitUntil(() => pool.liveSlots == 1);
    decisions.add((delta: 1, retireParked: false));
    final second = await nextWorker();
    expect(second.pid, isNot(first.pid));
    decisions.add((delta: -1, retireParked: false));
    File('release_${survivor.index}').createSync();
    // The first test and its teardown already account for two timeline
    // entries. Wait for the survivor to park before releasing its peer.
    await waitUntil(File('closed_${survivor.index}').existsSync);
    File('release_${second.index}').createSync();
    final continued = await nextWorker();
    expect(continued.pid, second.pid);
    decisions.add((delta: 1, retireParked: false));
    final resumed = await nextWorker();
    expect(resumed.pid, first.pid);
    decisions.add((delta: -1, retireParked: true));
    File('release_${continued.index}').createSync();
    await waitUntil(() => pool.liveSlots == 1);
    expect(pool.liveWorkerPids.single.pid, first.pid);
    decisions.add((delta: 1, retireParked: false));
    final replacement = await nextWorker();
    expect(pool.liveWorkerPids.map((entry) => entry.workerId), unorderedEquals([0, 3]));
    // The original worker has a snapshot from its first batch. Lose the
    // process while parked, then drain the queue without resuming it.
    decisions.add((delta: -1, retireParked: false));
    File('release_${resumed.index}').createSync();
    await waitUntil(File('closed_${resumed.index}').existsSync);
    File('release_${replacement.index}').createSync();
    expect((await nextWorker()).pid, replacement.pid);
    expect(Process.killPid(first.pid), isTrue);
    await waitUntil(() => pool.liveWorkerPids.length == 1);
    File('finish').createSync();
    final completed = await results;
    expect(decisions.hasListener, isFalse);
    expect(completed, hasLength(files.length));
    expect(completed.values.every((result) => result.passed), isTrue);
    expect(pool.workersUsed, 2);
    final coverage = LineCoverage();
    for (final report in await pool.coverage('fixture')) {
      coverage.add(report, (uri) => uri == 'package:fixture/work.dart' ? 'lib/work.dart' : null);
    }
    final lcov = await coverage.toLcov();
    for (final work in [first, second, continued]) {
      expect(lcov, contains('DA:${work.index + 1},1\n'));
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  const reloads = '--watch reloads and runs again after workers paused, crashed and exited for memory';
  test(reloads, timeout: const Timeout(Duration(minutes: 1)), () async {
    final files = [for (var index = 0; index < 6; index++) 'test/watch/file_${index}_test.dart'];
    final gates = Directory('watch_gates')..createSync();
    for (final (index, file) in files.indexed) {
      (File(file)..createSync(recursive: true)).writeAsStringSync('''
import 'dart:io';
import 'package:test/test.dart';

void main() {
  tearDownAll(() {
    if (File('watch_gates/crash').existsSync()) exit(3);
  });
  test('work $index', () async {
    File('watch_gates/running_$index').createSync();
    while (!File('watch_gates/release_$index').existsSync() && !File('watch_gates/finish').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  });
}
''');
    }
    // Without a test at first, one per worker.
    final empty = [for (var index = 0; index < 3; index++) 'test/watch/empty_${index}_test.dart'];
    void writeEmpty(String body) {
      for (final file in empty) {
        File(file).writeAsStringSync("import 'package:test/test.dart';\nvoid main() {$body}\n");
      }
    }

    writeEmpty('');
    final sdk = Sdk.dart(dartSdkOfHottest());
    // Like --watch on a machine where it starts with three.
    final options = Options(
      workers: 3,
      autoScaleWorkers: true,
      watch: true,
      dartFlags: null,
      name: null,
      forceCompile: false,
      excludes: const {},
      paths: const [],
      isolation: Isolation.file,
      verbose: false,
      totalShards: 1,
      shardIndex: 0,
      seed: null,
      fileReporters: const [],
      coveragePath: null,
      allowNetwork: false,
      sdk: null,
    );
    final dill = File('build/hottest/watch_pool.dill');
    final (:compiler, :entry, broken: _, isEntryIntact: _) = await compileTestFiles(sdk, dill, options, [
      ...files,
      ...empty,
    ], entry: File('build/hottest/entry.dart'));
    final decisions = StreamController<ScaleDecision>.broadcast(sync: true);
    final pool = WorkerPool(sdk, dill, options, [...files, ...empty], scaleDecisions: decisions.stream);
    addTearDown(() async {
      File('${gates.path}/finish').createSync();
      await pool.exit();
      await decisions.close();
      await compiler.quit();
    });
    Future<void> waitUntil(bool Function() condition) async {
      final clock = Stopwatch()..start();
      while (!condition()) {
        if (clock.elapsed > const Duration(seconds: 15)) {
          fail('Timed out waiting for workers: ${pool.liveWorkerPids}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    Set<int> running() => {
      for (final file in gates.listSync())
        if (RegExp(r'running_(\d+)$').firstMatch(file.path) case final match?) int.parse(match[1]!),
    };
    void open(String gate) => File('${gates.path}/$gate').createSync();
    void reset() {
      for (final file in gates.listSync()) {
        file.deleteSync();
      }
    }

    Future<void> reload({required int workers, required int tests}) async {
      expect(pool.liveWorkerPids, hasLength(workers));
      final delta = await compiler.recompile(entry, [
        for (final file in [files.first, ...empty]) File(file).absolute.uri,
      ]);
      expect(await pool.hotReload(delta!, isAffected: (_) => true), isTrue);
      compiler.accept();
      expect(await pool.redeclare(), hasLength(tests));
    }

    var names = await pool.start();
    // Its tearDownAll crashes the worker that pauses.
    var results = pool.runAll(names, null);
    await waitUntil(() => running().length == 3);
    decisions.add((delta: -1, retireParked: false));
    open('crash');
    open('release_${running().first}');
    await waitUntil(() => pool.liveWorkerPids.length == 2);
    File('${gates.path}/crash').deleteSync();
    open('finish');
    expect(await results, hasLength(files.length));
    expect(pool.slots, 3);
    await reload(workers: 2, tests: files.length);

    // Low memory ends the paused worker, and the next run starts with fewer.
    reset();
    names = [for (final declaration in pool.declarations) declaration.name];
    results = pool.runAll(names, null);
    await waitUntil(() => running().length == 3);
    decisions.add((delta: -1, retireParked: true));
    open('release_${running().first}');
    await waitUntil(() => pool.liveWorkerPids.length == 2);
    open('finish');
    final completed = await results;
    expect(completed.values.every((result) => result.passed), isTrue);
    expect(pool.slots, 2);
    // Also after a run that memory did not limit.
    names = [for (final declaration in pool.declarations) declaration.name];
    // A test that passes loses the log of its failure, the others keep theirs.
    final failureLogs = FailureLogs();
    final logs = {for (final test in pool.declarations) test.name: _logFailure(failureLogs, test)};
    expect(await pool.runAll(names, null, files: {files.first}, failureLogs: failureLogs), hasLength(1));
    expect(names.where((name) => !logs[name]!.existsSync()), [startsWith(files.first)]);
    expect(pool.slots, 2);
    writeEmpty("test('new', () {});");
    await reload(workers: 2, tests: files.length + empty.length);
  });
}

File _logFailure(FailureLogs logs, Declaration test) {
  final result = TestResult(1, ['failed before'], '');
  return File(logs.writeFailure(test: test, result: result, isolation: Isolation.file, flutter: false)!);
}
