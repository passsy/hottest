import 'dart:async';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/worker_scaler.dart';
import 'package:test/test.dart';

void main() {
  test('worker pool lifecycle', () async {
    final files = [for (var index = 0; index < 7; index++) 'test/pool/file_${index}_test.dart'];
    for (final (index, file) in files.indexed) {
      (File(file)..createSync(recursive: true)).writeAsStringSync('''
import 'dart:io';
import 'package:test/test.dart';

Future<void> waitFor(String gate) async {
  while (!File(gate).existsSync() && !File('finish').existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> main() async {
  File('declaring').createSync();
  await waitFor('ready');
  test('work $index', () async {
    File('running_${index}_\$pid').createSync();
    await waitFor('release_$index');
  });
}
''');
    }
    final sdk = Sdk.dart(dartSdkOfHottest());
    final options = Options.parse(['--workers=1']);
    await writeEntry(files, sdk: sdk);
    final wrapper = File('build/hottest/probe.dart')
      ..writeAsStringSync('''
import 'dart:io';
import 'entry.dart' as entry;

Future<void> main() async {
  if (File('block_start').existsSync()) {
    File('pending').createSync();
    while (File('block_start').existsSync() && !File('finish').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    exit(3);
  }
  await entry.main();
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
    final pool = WorkerPool(
      sdk,
      dill,
      options,
      files,
      scaleDecisions: decisions.stream,
      timelineClock: Stopwatch()..start(),
    );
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
    await waitUntil(() => pool.timeline.length == 2);
    File('release_${second.index}').createSync();
    expect((await nextWorker()).pid, second.pid);
    decisions.add((delta: 1, retireParked: false));
    final resumed = await nextWorker();
    expect(resumed.pid, first.pid);
    decisions.add((delta: -1, retireParked: true));
    File('release_${resumed.index}').createSync();
    await waitUntil(() => pool.liveSlots == 1);
    expect(pool.liveWorkerPids.single.pid, second.pid);
    decisions.add((delta: 1, retireParked: false));
    await nextWorker();
    expect(pool.liveWorkerPids.map((entry) => entry.workerId), unorderedEquals([2, 3]));
    File('finish').createSync();
    final completed = await results;
    expect(decisions.hasListener, isFalse);
    expect(completed, hasLength(files.length));
    expect(completed.values.every((result) => result.passed), isTrue);
    expect(pool.workersUsed, 2);
  }, timeout: const Timeout(Duration(minutes: 1)));
}
