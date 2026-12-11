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

  test('corrupt or legacy timings.json degrades cleanly to empty history', () {
    File('$historyDir/timings.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('{not valid json');
    expect(loadHistory().timingsByFile, isEmpty);

    File('$historyDir/timings.json').writeAsStringSync(jsonEncode({'test/a_test.dart old name': 123}));
    expect(loadHistory().timingsByFile, isEmpty);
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
    first.save(isolatePerTest: true);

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
    second.save(isolatePerTest: true);

    final reloaded = loadHistory();
    // Unrun position 0 of a_test.dart and untouched b_test.dart are kept; deleted_test.dart is pruned.
    expect(reloaded.timingMs('test/a_test.dart', 0), 10);
    expect(reloaded.timingMs('test/a_test.dart', 1), 25);
    expect(reloaded.timingMs('test/b_test.dart', 0), 30);
    expect(reloaded.timingMs('test/b_test.dart', 1), 40);
    expect(reloaded.timingsByFile.containsKey('test/deleted_test.dart'), isFalse);
  });
}
