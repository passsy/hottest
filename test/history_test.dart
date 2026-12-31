import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/run/history.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;
  late String historyDir;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('hottest_history_test_');
    historyDir = '${temp.path}/build/hottest';
  });

  tearDown(() {
    temp.deleteSync(recursive: true);
  });

  void createTestFile(String path) {
    File('${temp.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync('void main() {}\n');
  }

  History loadHistory() => History(directory: historyDir, projectRoot: temp.path);

  test('corrupt or legacy timings.json degrades cleanly and is rewritten on save', () {
    createTestFile('test/a_test.dart');
    File('$historyDir/timings.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('{not valid json');
    expect(loadHistory().timingsByFile, isEmpty);

    File('$historyDir/timings.json').writeAsStringSync(jsonEncode({'test/a_test.dart old name': 123}));
    final history = loadHistory();
    expect(history.timingsByFile, isEmpty);

    history.recordTimings(
      {'test/a_test.dart': 1},
      {
        'test/a_test.dart': {0: 42},
      },
    );
    history.save();
    expect(loadHistory().timingMs('test/a_test.dart', 0), 42);
  });

  test('positional timings stay bounded, preserve partial runs, and prune deleted files', () {
    createTestFile('test/a_test.dart');
    createTestFile('test/b_test.dart');
    createTestFile('test/deleted_test.dart');

    final first = loadHistory();
    first.recordTimings(
      {'test/a_test.dart': 2, 'test/b_test.dart': 2, 'test/deleted_test.dart': 1},
      {
        'test/a_test.dart': {0: 10, 1: 20},
        'test/b_test.dart': {0: 30, 1: 40},
        'test/deleted_test.dart': {0: 50},
      },
    );
    first.save();

    // Isolate-per-test mode writes only timings.json.
    expect(File('$historyDir/timings.json').existsSync(), isTrue);
    expect(File('$historyDir/failed.json').existsSync(), isFalse);
    expect(File('$historyDir/ordered.json').existsSync(), isFalse);
    expect(File('$historyDir/set_up.json').existsSync(), isFalse);
    expect(File('$historyDir/tearing_down.json').existsSync(), isFalse);

    // Delete one file and run only a single test of a_test.dart (e.g. --name).
    File('${temp.path}/test/deleted_test.dart').deleteSync();
    final second = loadHistory();
    expect(second.timingMs('test/a_test.dart', 0), 10);
    expect(second.timingMs('test/a_test.dart', 1), 20);
    expect(second.fileDurationMs('test/b_test.dart'), 70);

    second.recordTimings(
      {'test/a_test.dart': 2},
      {
        'test/a_test.dart': {1: 25},
      },
    );
    second.save();

    final reloaded = loadHistory();
    // Unrun position 0 of a_test.dart and untouched b_test.dart are kept; deleted_test.dart is pruned.
    expect(reloaded.timingMs('test/a_test.dart', 0), 10);
    expect(reloaded.timingMs('test/a_test.dart', 1), 25);
    expect(reloaded.timingMs('test/b_test.dart', 0), 30);
    expect(reloaded.timingMs('test/b_test.dart', 1), 40);
    expect(reloaded.timingsByFile.containsKey('test/deleted_test.dart'), isFalse);
  });

  test(
    'failing tests keep their last passing timing, record failed duration if never passed, and track failed positions',
    () {
      createTestFile('test/a_test.dart');
      createTestFile('test/b_test.dart');

      // Run 1: a[0] passes (50ms), a[1] fails on first ever run (4000ms), b[0] fails (300ms).
      final first = loadHistory();
      first.recordTimings(
        {'test/a_test.dart': 2, 'test/b_test.dart': 1},
        {
          'test/a_test.dart': {0: 50},
        },
        failedMs: {
          'test/a_test.dart': {1: 4000},
          'test/b_test.dart': {0: 300},
        },
        ranPositions: {
          'test/a_test.dart': {0, 1},
          'test/b_test.dart': {0},
        },
      );
      first.save();

      expect(File('$historyDir/failed.json').existsSync(), isFalse);
      final afterFirst = loadHistory();
      expect(afterFirst.timingMs('test/a_test.dart', 0), 50);
      expect(afterFirst.timingMs('test/a_test.dart', 1), 4000);
      expect(afterFirst.timingMs('test/b_test.dart', 0), 300);
      expect(afterFirst.failedAt('test/a_test.dart', 0), isFalse);
      expect(afterFirst.failedAt('test/a_test.dart', 1), isTrue);
      expect(afterFirst.failedAt('test/b_test.dart', 0), isTrue);

      // Run 2 (partial: only a_test.dart): a[0] now fails (9000ms) -> keeps last
      // passing time 50ms; a[1] passes (120ms) -> replaces 4000ms and clears failed.
      // Untouched b_test.dart stays failed.
      afterFirst.recordTimings(
        {'test/a_test.dart': 2},
        {
          'test/a_test.dart': {1: 120},
        },
        failedMs: {
          'test/a_test.dart': {0: 9000},
        },
        ranPositions: {
          'test/a_test.dart': {0, 1},
        },
      );
      afterFirst.save();

      final afterSecond = loadHistory();
      expect(afterSecond.timingMs('test/a_test.dart', 0), 50);
      expect(afterSecond.timingMs('test/a_test.dart', 1), 120);
      expect(afterSecond.failedAt('test/a_test.dart', 0), isTrue);
      expect(afterSecond.failedAt('test/a_test.dart', 1), isFalse);
      expect(afterSecond.failedAt('test/b_test.dart', 0), isTrue);
    },
  );

  test('persists tearingDown files in timings.json, merges partial runs, clears and prunes them', () {
    createTestFile('test/a_test.dart');
    createTestFile('test/b_test.dart');
    createTestFile('test/deleted_test.dart');

    final first = loadHistory();
    first.recordTimings(
      {'test/a_test.dart': 2, 'test/b_test.dart': 1, 'test/deleted_test.dart': 1},
      {
        'test/a_test.dart': {0: 10, 1: 20},
        'test/b_test.dart': {0: 30},
        'test/deleted_test.dart': {0: 40},
      },
      tearingDownFiles: {'test/a_test.dart', 'test/deleted_test.dart'},
    );
    first.save();

    expect(File('$historyDir/tearing_down.json').existsSync(), isFalse);
    final afterFirst = loadHistory();
    expect(afterFirst.tearingDown, {'test/a_test.dart', 'test/deleted_test.dart'});

    // Partial run of b_test.dart keeps a_test.dart and prunes deleted_test.dart.
    File('${temp.path}/test/deleted_test.dart').deleteSync();
    afterFirst.recordTimings(
      {'test/b_test.dart': 1},
      {
        'test/b_test.dart': {0: 35},
      },
      notTearingDownFiles: {'test/b_test.dart'},
    );
    afterFirst.save();

    final afterSecond = loadHistory();
    expect(afterSecond.tearingDown, {'test/a_test.dart'});

    // Removing tearDownAll from a_test.dart clears it once all tests run without tearing down.
    afterSecond.recordTimings(
      {'test/a_test.dart': 2},
      {
        'test/a_test.dart': {0: 12, 1: 22},
      },
      notTearingDownFiles: {'test/a_test.dart'},
    );
    afterSecond.save();

    final afterThird = loadHistory();
    expect(afterThird.tearingDown, isEmpty);
  });
}
