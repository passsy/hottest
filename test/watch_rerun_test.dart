import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:test/test.dart';

void main() {
  group('RunCancellation', () {
    test('a cancelled batch can report notRun while the previous file still has to tear down', () async {
      final directory = Directory.systemTemp.createTempSync('hottest_cancel_');
      addTearDown(() => directory.deleteSync(recursive: true));
      // Send the two results in order, without racing a real tearDownAll.
      final script = File('${directory.path}/worker.dart')
        ..writeAsStringSync('''
import 'dart:io';

void main() {
  stdin.readLineSync();
  print('${protocolPrefix}READY {"tests":[]}');
  while (true) {
    final line = stdin.readLineSync();
    if (line == null || line == 'EXIT') return;
    if (line == 'RUN pending') continue;
    print('${protocolPrefix}RESULT {"ms":0,"errors":[],"notRun":\${line == 'RUN cancelled'}}');
  }
}
''');
      final worker = await Worker.start(const WorkerId(0), Sdk.dart(dartSdkOfHottest()), script, Options.parse([]), {});
      addTearDown(worker.kill);
      await worker.ready;
      worker
        ..previousFile = 'first'
        ..lastFile = 'second';
      final cancelled = await worker.runBatch(['cancelled']).single;
      expect(cancelled.notRun, isTrue);
      expect(worker.openFiles, {'first', 'second'});
      await worker.runBatch(['started']).single;
      expect(worker.openFiles, {'second'});

      worker
        ..previousFile = 'second'
        ..lastFile = 'third';
      final pending = worker.runBatch(['pending']).single;
      final cancel = RunCancellation()..cancel();
      await worker.killForCancellation(cancel);
      await pending;
      expect(cancel.killedFiles, {'second', 'third'});
    });

    test('completes once and preserves the first reason', () async {
      final token = RunCancellation();
      expect(token.isCancelled, isFalse);
      expect(token.reason, isNull);

      token.cancel('foo.dart changed');
      expect(token.isCancelled, isTrue);
      expect(token.reason, 'foo.dart changed');
      await token.future;

      token.cancel('bar.dart changed');
      expect(token.reason, 'foo.dart changed');
    });
  });

  group('InterruptStreaks', () {
    test('lets a file complete after five interrupted runs in a row', () {
      final streaks = InterruptStreaks();
      void interrupt() => streaks.addRun(['a', 'b'], interrupted: {'a', 'b'}, started: {'a'});
      for (int i = 0; i < 4; i++) {
        interrupt();
      }
      expect(streaks.canInterrupt(['a', 'b']), isTrue);
      interrupt();
      expect(streaks.canInterrupt(['a']), isFalse);
      expect(streaks.canInterrupt(['a', 'b']), isFalse);
      // It never started.
      expect(streaks.canInterrupt(['b']), isTrue);

      // A run without it says nothing about it.
      streaks.addRun(['b'], interrupted: {}, started: {'b'});
      expect(streaks.canInterrupt(['a']), isFalse);
      streaks.addRun(['a'], interrupted: {}, started: {'a'});
      expect(streaks.canInterrupt(['a']), isTrue);
    });

    test('starts over when the file completes in between, or on request', () {
      final streaks = InterruptStreaks();
      void interrupt() => streaks.addRun(['a'], interrupted: {'a'}, started: {'a'});
      for (int i = 0; i < 4; i++) {
        interrupt();
      }
      streaks.addRun(['a'], interrupted: {}, started: {'a'});
      interrupt();
      expect(streaks.canInterrupt(['a']), isTrue);
      for (int i = 0; i < 4; i++) {
        interrupt();
      }
      expect(streaks.canInterrupt(['a']), isFalse);
      streaks.clear();
      expect(streaks.canInterrupt(['a']), isTrue);
    });
  });

  test('selectTests picks the tests of the shard among those that match', () {
    const names = ['test/a_test.dart x1', 'test/a_test.dart y', 'test/a_test.dart x2', 'test/b_test.dart x3'];
    List<int> select(List<String> arguments, String? filter, {Set<String>? files}) =>
        selectTests(names, filter, files: files, options: Options.parse(arguments));
    expect(select([], null), [0, 1, 2, 3]);
    expect(select([], 'x', files: {'test/a_test.dart'}), [0, 2]);
    expect(select(['--total-shards=2', '--shard-index=0'], 'x'), [0, 3]);
    expect(select(['--total-shards=2', '--shard-index=1'], 'x'), [2]);
  });

  group('FileRunWindows', () {
    test('matches only the test file active when the change happened', () {
      final windows = FileRunWindows();
      final t0 = DateTime.utc(2026, 1, 1, 12);
      final t1 = t0.add(const Duration(milliseconds: 500));
      final t2 = t0.add(const Duration(seconds: 5));

      windows
        ..startFile('test/a_test.dart', t0)
        ..endFile('test/a_test.dart', t1)
        ..startFile('test/b_test.dart', t1);

      // Edit during a_test's window matches a_test, not b_test.
      expect(
        windows.wasActive(
          ['test/a_test.dart'],
          eventAt: t0.add(const Duration(milliseconds: 200)),
          changedAt: t0.add(const Duration(milliseconds: 200)),
        ),
        isTrue,
      );
      expect(
        windows.wasActive(
          ['test/b_test.dart'],
          eventAt: t0.add(const Duration(milliseconds: 200)),
          changedAt: t0.add(const Duration(milliseconds: 200)),
        ),
        isFalse,
      );

      // Edit while b_test is running does NOT match a_test (already finished).
      expect(windows.wasActive(['test/a_test.dart'], eventAt: t2, changedAt: t2), isFalse);
      expect(windows.wasActive(['test/b_test.dart'], eventAt: t2, changedAt: t2), isTrue);
    });

    test('handles coarse stat timestamps and deleted files', () {
      final windows = FileRunWindows();
      final start = DateTime.utc(2026, 1, 1, 12, 0, 10, 250);
      final end = DateTime.utc(2026, 1, 1, 12, 0, 10, 400);
      windows
        ..startFile('test/a_test.dart', start)
        ..endFile('test/a_test.dart', end);

      // Stat truncated to whole second (Windows) while event arrived in window.
      expect(
        windows.wasActive(
          ['test/a_test.dart'],
          eventAt: DateTime.utc(2026, 1, 1, 12, 0, 10, 350),
          changedAt: DateTime.utc(2026, 1, 1, 12, 0, 10),
        ),
        isTrue,
      );

      // Change strictly after end does not match.
      expect(
        windows.wasActive(
          ['test/a_test.dart'],
          eventAt: end.add(const Duration(milliseconds: 100)),
          changedAt: end.add(const Duration(milliseconds: 100)),
        ),
        isFalse,
      );

      // Deleted file (changedAt == null) uses lateTolerance.
      expect(windows.wasActive(['test/a_test.dart'], eventAt: end.add(const Duration(milliseconds: 200))), isTrue);
      expect(windows.wasActive(['test/a_test.dart'], eventAt: end.add(const Duration(seconds: 2))), isFalse);
    });

    test('tracks concurrent batches for the same file and declaring phases', () {
      final windows = FileRunWindows();
      final t0 = DateTime.utc(2026, 1, 1, 12);
      final t1 = t0.add(const Duration(seconds: 1));
      final t2 = t0.add(const Duration(seconds: 2));

      windows
        ..startFile('test/a_test.dart', t0)
        ..startFile('test/a_test.dart', t1)
        ..endFile('test/a_test.dart', t1);
      expect(windows.isAnySourceActive(['test/a_test.dart']), isTrue);
      windows.endFile('test/a_test.dart', t2);
      expect(windows.isAnySourceActive(['test/a_test.dart']), isFalse);

      // Declaring phase only matches when includeDeclaring is true.
      windows
        ..startDeclaring(t2)
        ..beginRun();
      expect(windows.wasActive(['test/a_test.dart'], eventAt: t0, changedAt: t0), isFalse);
      expect(windows.wasActive(['test/other_test.dart'], eventAt: t2, changedAt: t2), isFalse);
      expect(windows.wasActive(['test/other_test.dart'], eventAt: t2, changedAt: t2, includeDeclaring: true), isTrue);
      windows
        ..endDeclaring(t2.add(const Duration(milliseconds: 50)))
        ..beginRun();
      expect(windows.wasActive(['test/other_test.dart'], eventAt: t2, changedAt: t2, includeDeclaring: true), isFalse);
    });
  });

  group('digestOfFile', () {
    test('distinguishes changed bytes and ignores missing files or directories', () {
      final dir = Directory.systemTemp.createTempSync('hottest_digest_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/data.txt')..writeAsStringSync('hello');
      final first = digestOfFile(file.path);
      expect(first, isNotNull);

      // Rewriting identical bytes keeps the exact same digest.
      file.writeAsStringSync('hello');
      expect(digestOfFile(file.path), first);

      // Changing a single byte changes the digest.
      file.writeAsStringSync('hellp');
      expect(digestOfFile(file.path), isNot(first));

      // Missing files and directories return null.
      expect(digestOfFile('${dir.path}/missing.txt'), isNull);
      expect(digestOfFile(dir.path), isNull);
    });
  });

  group('formatChangedNames', () {
    test('formats up to two unique names with overflow count', () {
      expect(formatChangedNames(['a.json']), 'a.json');
      expect(formatChangedNames(['a.json', 'a.json', 'b.json']), 'a.json, b.json');
      expect(formatChangedNames(['a.json', 'b.json', 'c.json', 'd.json']), 'a.json, b.json and 2 more');
    });
  });

  test('shortNames keeps the paths of files with the same name', () {
    expect(shortNames({'lib/a.dart', 'test/b.dart'}), {'a.dart', 'b.dart'});
    expect(shortNames({'lib/x/model.dart', 'lib/y/model.dart', 'lib/a.dart'}), {
      'lib/x/model.dart',
      'lib/y/model.dart',
      'a.dart',
    });
    // A file at the root of the project that a test reads.
    expect(shortNames({'lib/model.dart'}, taken: {'model.dart'}), {'lib/model.dart'});
  });

  group('formatChangedRead', () {
    test('names the directory, with a capital only at the start of a sentence', () {
      expect(formatChangedRead('test/vault', isInDirectory: true), 'file in test/vault/');
      expect(formatChangedRead('test/vault', isInDirectory: true, capitalize: true), 'File in test/vault/');
    });

    test('leaves the name of a file as it is', () {
      expect(formatChangedRead('file in progress.txt', isInDirectory: false, capitalize: true), 'file in progress.txt');
    });

    test('ends a directory with the separator that its path has', () {
      String name(String path, {required bool isWindows}) {
        return formatChangedRead(path, isInDirectory: true, isWindows: isWindows);
      }

      expect(name(r'C:\shared\fixtures', isWindows: true), r'file in C:\shared\fixtures\');
      expect(name(r'D:\', isWindows: true), r'file in D:\');
      expect(name('test/vault', isWindows: true), 'file in test/vault/');
      // Elsewhere a backslash is part of the name.
      expect(name(r'test/a\b', isWindows: false), r'file in test/a\b/');
    });
  });
}
