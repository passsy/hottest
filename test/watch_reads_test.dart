// A cold compile of a Flutter test takes longer than the default 30s on CI.
@Timeout.factor(4)
library;

import 'dart:io';

import 'package:test/test.dart';

import 'src/e2e.dart';

/// End-to-end tests of `hottest --watch` with tests that read files by path.
void main() {
  test('runs the test files that read the changed file', () async {
    final fixture = await _fixture();
    fixture
      ..write('README.md', 'one')
      ..write('fixtures/user.json', '1')
      ..write('fixtures/all/one.txt', '1')
      ..write('fixtures/deep/er/one.txt', '1')
      ..write('lib/source.dart', 'int source() => 1;\n')
      ..write('test/none_test.dart', _test('none'))
      ..write('test/json_test.dart', _test('json', body: "File('fixtures/user.json').readAsStringSync();"))
      ..write('test/list_test.dart', _test('list', body: "Directory('fixtures/all').listSync();"))
      ..write('test/tree_test.dart', _test('tree', body: "Directory('fixtures/deep').listSync(recursive: true);"))
      ..write('test/missing_test.dart', _test('missing', body: "File('fixtures/new/later.txt').existsSync();"))
      ..write('test/source_test.dart', _test('source', body: "File('lib/source.dart').readAsStringSync();"));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 6);
    await watch.next('Watching ');
    fixture.runCounts();
    Future<void> expectRuns(String name) async {
      await watch.nextSummary(passed: 1);
      expect(fixture.runCounts(), {name: 1}, reason: watch.log);
    }

    await _pause();
    fixture.write('README.md', 'two');
    await _pause();
    fixture.write('fixtures/user.json', '2');
    await expectRuns('json');
    expect(watch.log, contains('(1 of 6 test files)'));

    await _pause();
    fixture.write('fixtures/all/two.txt', '2');
    await expectRuns('list');
    await _pause();
    fixture.write('fixtures/all/one.txt', '2');
    await expectRuns('list');
    await _pause();
    fixture.delete('fixtures/all/one.txt');
    await expectRuns('list');
    await _pause();
    fixture.write('fixtures/deep/er/one.txt', '2');
    await expectRuns('tree');
    await _pause();
    fixture.write('fixtures/new/later.txt', '1');
    await expectRuns('missing');
    await _pause();
    fixture.write('fixtures/new/later.txt', '2');
    await expectRuns('missing');
    // No library of the tests, only read as text.
    await _pause();
    fixture.write('lib/source.dart', 'int source() => 2;\n');
    await expectRuns('source');

    // A filtered run forgets nothing.
    watch.send('none');
    await watch.nextSummary(passed: 1, filter: 'none');
    await _pause();
    fixture.write('fixtures/user.json', '3');
    await watch.next('The change affects no test that matches the filter "none"');
    watch.send('runs');
    await watch.nextSummary(passed: 6, filter: 'runs');
    fixture.runCounts();
    await _pause();
    fixture.write('fixtures/user.json', '4');
    await watch.nextSummary(passed: 1, filter: 'runs');
    expect(fixture.runCounts(), {'json': 1}, reason: watch.log);
    expect(watch.log, isNot(contains(RegExp('restart|did not rerun', caseSensitive: false))));
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('declares the tests that a file lists again', () async {
    final fixture = await _fixture();
    fixture
      ..write('test/cases.json', '[]')
      ..write('test/other_test.dart', _test('other'))
      ..write('test/cases_test.dart', '''
import 'dart:convert';
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

final cases = jsonDecode(File('test/cases.json').readAsStringSync()) as List;

void main() {
  for (final name in cases) {
    test(name, () => recordRun(name as String));
  }
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.runCounts();

    await _pause();
    fixture.write('test/cases.json', '["a"]');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'a': 1}, reason: watch.log);
    await _pause();
    fixture.write('test/cases.json', '["b", "c"]');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'b': 1, 'c': 1}, reason: watch.log);
    // The new workers run the code as it is now, too.
    await _pause();
    fixture.write('test/other_test.dart', _test('edited'));
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'edited': 1}, reason: watch.log);
    await _pause();
    fixture.write('test/cases.json', '["d"]');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'d': 1}, reason: watch.log);
    watch.send('');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'d': 1, 'edited': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('stops rerunning a test that changes what it reads', () async {
    final fixture = await _fixture();
    fixture
      ..write('input.json', '0')
      ..write('test/none_test.dart', _test('none'))
      ..write(
        'test/unique_test.dart',
        _test('unique', body: r"File('out_${DateTime.now().microsecondsSinceEpoch}').writeAsStringSync('');"),
      )
      ..write(
        'test/writes_test.dart',
        _test(
          'writes',
          body:
              r"File('input.json').readAsStringSync(); File('out.json').writeAsStringSync('${DateTime.now().microsecondsSinceEpoch}');",
        ),
      );
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    // Once more, as a save during the run looks the same.
    await watch.nextSummary(passed: 2);
    await watch.next('did not rerun, though out');
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(fixture.runCounts(), {'none': 1, 'unique': 2, 'writes': 2}, reason: watch.log);

    // A save outside a run still counts.
    await _pause();
    fixture.write('input.json', '1');
    await watch.nextSummary(passed: 1);
    await watch.next('test/writes_test.dart did not rerun, though out.json changed while tests ran.');
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(fixture.runCounts(), {'writes': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('runs again for a save during the run, also after a crash', () async {
    final fixture = await _fixture();
    fixture
      ..write('slow.txt', '0')
      ..write('crash.txt', '0')
      ..write(
        'test/slow_test.dart',
        _test(
          'slow',
          body: "File('slow.txt').readAsStringSync(); await Future<void>.delayed(const Duration(seconds: 2));",
        ),
      )
      ..write(
        'test/crash_test.dart',
        _test('crash', body: "if (File('crash.txt').readAsStringSync() == '0') exit(3);"),
      );
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1, failed: 1);
    await watch.next('Watching ');
    fixture.runCounts();

    await _pause();
    fixture.write('crash.txt', '1');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts().keys, ['crash'], reason: watch.log);

    await _pause();
    fixture.write('slow.txt', '1');
    while (!fixture.runCounts().containsKey('slow')) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    fixture.write('slow.txt', '2');
    await watch.nextSummary(passed: 1);
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'slow': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('waits for a program that compiles', () async {
    final fixture = await _fixture();
    fixture
      ..write('input.txt', '0')
      ..write('test/reads_test.dart', _test('reads', body: "File('input.txt').readAsStringSync();"))
      ..write('test/none_test.dart', _test('none'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    fixture.runCounts();

    await _pause();
    fixture.write('test/none_test.dart', 'void main() => nothing;\n');
    await watch.next('compile failed');
    await _pause();
    fixture.write('input.txt', '1');
    await watch.next('compile failed');
    expect(fixture.runCounts(), isEmpty);
    await _pause();
    fixture.write('test/none_test.dart', _test('none'));
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'reads': 1, 'none': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('finds a file read through symlinks, also when they lead to another place', () async {
    final fixture = await _fixture();
    fixture
      ..write('one/data.txt', '1')
      ..write('two/data.txt', '2')
      ..write('test/none_test.dart', _test('none'))
      ..write(
        'test/reads_test.dart',
        _test('reads', body: "recordRun(File('fixtures/link/data.txt').readAsStringSync());"),
      );
    Link('${fixture.root}/middle').createSync('one');
    Link('${fixture.root}/fixtures/link').createSync('../middle', recursive: true);
    // macOS reports changes from shortly before the watch.
    await Future<void>.delayed(const Duration(seconds: 3));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    fixture.runCounts();
    Future<void> expectRun(String content) async {
      await watch.nextSummary(passed: 1);
      expect(fixture.runCounts(), {'reads': 1, content: 1}, reason: watch.log);
      await _pause();
    }

    void link(String path, String target) {
      Link('${fixture.root}/new').createSync(target);
      Link('${fixture.root}/new').renameSync('${fixture.root}/$path');
    }

    await _pause();
    fixture.write('one/data.txt', 'one');
    await expectRun('one');
    link('middle', 'two');
    await expectRun('2');
    fixture.write('two/data.txt', 'two');
    await expectRun('two');
    link('fixtures/link', '../one');
    await expectRun('one');
    fixture.write('one/data.txt', 'last');
    await expectRun('last');
    expect(await watch.quit(), 0, reason: watch.log);
  }, testOn: '!windows');

  test('notices the file that a symlink leads to once it exists', () async {
    final fixture = await _fixture();
    fixture
      ..write('one/data.txt', '1')
      ..write('test/none_test.dart', _test('none'))
      ..write('test/dangling_test.dart', _test('dangling', body: "File('fixtures/dangling').existsSync();"))
      ..write('test/circle_test.dart', _test('circle', body: "File('fixtures/circle').existsSync();"))
      ..write('test/nested_test.dart', _test('nested', body: "File('fixtures/link/new/later.txt').existsSync();"));
    Link('${fixture.root}/fixtures/link').createSync('../one', recursive: true);
    Link('${fixture.root}/fixtures/dangling').createSync('../missing.txt');
    Link('${fixture.root}/fixtures/circle').createSync('circle');
    // macOS reports the new symlinks to a watch that starts right after.
    await Future<void>.delayed(const Duration(seconds: 3));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 4);
    await watch.next('Watching ');
    fixture.runCounts();

    await _pause();
    fixture.write('missing.txt', '1');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'dangling': 1}, reason: watch.log);
    await _pause();
    fixture.write('one/new/later.txt', '1');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'nested': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  }, testOn: '!windows');

  test('runs a file again whose tearDownAll crashed while the next one waited', () async {
    final fixture = await _fixture();
    fixture
      ..write('down.txt', '0')
      ..write('test/b_test.dart', _test('b'))
      ..write('test/a_test.dart', """
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  tearDownAll(() {
    if (File('down.txt').readAsStringSync() == '0') exit(3);
  });
  test('a', () => recordRun('a'));
}
""");
    final watch = await fixture.watch(['--workers=1']);
    await watch.next('Watching ');
    fixture.runCounts();
    await _pause();
    fixture.write('down.txt', '1');
    await watch.next('down.txt changed');
    await watch.next('1 passed');
    expect(fixture.runCounts().keys, contains('a'), reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('--isolation=test: runs a test again that ended its isolate', () async {
    final fixture = await _fixture();
    fixture
      ..write('kill.txt', '0')
      ..write('test/none_test.dart', _test('none'))
      ..write(
        'test/kill_test.dart',
        "import 'dart:isolate';\n${_test('kill', body: """
if (File('kill.txt').readAsStringSync() == '0') {
      Isolate.current.kill(priority: Isolate.immediate);
      await Future<void>.delayed(const Duration(seconds: 1));
    }""")}",
      );
    final watch = await fixture.watch(['--workers=1', '--isolation=test']);
    await watch.nextSummary(passed: 1, failed: 1);
    await watch.next('Watching ');
    fixture.runCounts();
    await _pause();
    fixture.write('kill.txt', '1');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'kill': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('reruns for what the last tearDownAll read with --isolation=test', () async {
    final fixture = await _fixture();
    fixture
      ..write('down.txt', '1')
      ..write('test/down_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  tearDownAll(() async {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    File('down.txt').readAsStringSync();
  });
  test('down', () => recordRun('down'));
}
''');
    final watch = await fixture.watch(['--workers=1', '--isolation=test']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.runCounts();
    await _pause();
    fixture.write('down.txt', '2');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'down': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a save while the session declares its tests counts', () async {
    final fixture = await _fixture();
    fixture
      ..write('name.txt', 'A')
      ..write('test/name_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

Future<void> main() async {
  final name = File('name.txt').readAsStringSync();
  recordRun('declares \$name');
  // Until the save, however late it is.
  while (!File('build/saved').existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  test(name, () => recordRun(name));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    final waited = Stopwatch()..start();
    while (!fixture.runCounts().containsKey('declares A')) {
      expect(waited.elapsed, lessThan(const Duration(seconds: 90)), reason: watch.log);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    // Windows tells whole seconds only.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    fixture
      ..write('name.txt', 'B')
      ..write('build/saved', '');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts()['B'], 1, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('notices the content of before after another directory was there', () async {
    final fixture = await _fixture();
    fixture
      ..write('fixtures/data.txt', 'A')
      ..write('other/data.txt', 'B')
      ..write('test/data_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('data', () => recordRun(File('fixtures/data.txt').readAsStringSync()));
''');
    // Old enough for hottest to know the content that the tests ran with.
    await Future<void>.delayed(const Duration(seconds: 2));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.runCounts();
    await _pause();
    Directory('${fixture.root}/fixtures').renameSync('${fixture.root}/old');
    Directory('${fixture.root}/other').renameSync('${fixture.root}/fixtures');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'B': 1}, reason: watch.log);
    await _pause();
    fixture.write('fixtures/data.txt', 'A');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'A': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a tool that writes into a hidden directory reruns nothing', () async {
    final fixture = await _fixture();
    fixture
      ..write('.tool/state', '1')
      ..write('.tool/read.txt', '1')
      ..write('input.txt', '1')
      ..write('test/hidden_test.dart', _test('hidden', body: "File('.tool/read.txt').readAsStringSync();"))
      ..write('test/tree_test.dart', _test('tree', body: "Directory('.').listSync(recursive: true);"))
      ..write('test/crash_test.dart', _test('crash', body: "if (File('input.txt').readAsStringSync() == '1') exit(3);"))
      // Outside the project, so they do not hide what else it reads.
      ..write(
        'test/temp_test.dart',
        _test('temp', body: r"for (int i = 0; i < 5000; i++) { File('${Directory.systemTemp.path}/no_$i'); }"),
      );
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3, failed: 1);
    await watch.next('Watching ');
    await Future<void>.delayed(const Duration(seconds: 2));
    fixture.runCounts();
    for (final content in ['2', '3']) {
      fixture
        ..write('.tool/state', content)
        ..write('.tool/.lock/owner', content)
        ..write('.lock/owner', content);
      Directory('${fixture.root}/.lock').deleteSync(recursive: true);
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(fixture.runCounts(), isEmpty, reason: watch.log);
    }
    fixture.write('.tool/read.txt', '2');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'hidden': 1}, reason: watch.log);
    await _pause();
    // What a crashed test read is unknown, any other change can matter to it.
    fixture.write('input.txt', '2');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'crash': 1, 'tree': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a shard runs all its tests', () async {
    final fixture = await _fixture();
    for (final name in ['a', 'b', 'c', 'd']) {
      fixture
        ..write('$name.txt', '1')
        ..write('test/${name}_test.dart', _test(name, body: "File('$name.txt').readAsStringSync();"));
    }
    final watch = await fixture.watch(['--workers=1', '--total-shards=2', '--shard-index=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    final shard = fixture.runCounts();
    expect(shard, hasLength(2));
    await _pause();
    fixture.write('${shard.keys.last}.txt', '2');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), shard, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('Enter declares the tests of a file that did not rerun', () async {
    final fixture = await _fixture();
    fixture
      ..write('name.txt', 'A')
      ..write('test/none_test.dart', _test('none'))
      ..write('test/name_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

final name = File('name.txt').readAsStringSync();

void main() {
  test(name, () async {
    recordRun(name);
    await Future<void>.delayed(const Duration(seconds: 2));
  });
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    fixture.runCounts();
    Future<void> saveOnceRunning(String running, String name) async {
      final waited = Stopwatch()..start();
      while (!fixture.runCounts().containsKey(running)) {
        expect(waited.elapsed, lessThan(const Duration(seconds: 60)), reason: '$running: ${watch.log}');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      fixture.write('name.txt', name);
    }

    // The first run has to be longer ago than what counts as its own change.
    await Future<void>.delayed(const Duration(seconds: 2));
    fixture.write('name.txt', 'B');
    await saveOnceRunning('B', 'C');
    await saveOnceRunning('C', 'D');
    await watch.next('test/name_test.dart did not rerun, though name.txt changed while tests ran.');
    watch.send('');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'D': 1, 'none': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('stops when two tests write what the other one reads', () async {
    final fixture = await _fixture();
    String writes(String name, String from, String to) =>
        _test(name, body: "File('$from').existsSync(); File('$to').writeAsStringSync(DateTime.now().toString());");
    fixture
      ..write('test/none_test.dart', _test('none'))
      ..write('test/a_test.dart', writes('a', 'b.txt', 'a.txt'))
      ..write('test/b_test.dart', writes('b', 'a.txt', 'b.txt'));
    final watch = await fixture.watch(['--workers=1']);
    await watch.next('did not rerun');
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(fixture.runCounts(), {'none': 1, 'a': 2, 'b': 2}, reason: watch.log);
    fixture.write('test/a_test.dart', writes('a', 'b.txt', 'a.txt').replaceFirst('void main', '\nvoid main'));
    await Future<void>.delayed(const Duration(seconds: 5));
    expect(fixture.runCounts(), {'a': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('stops when a file writes while it declares its tests', () async {
    final fixture = await _fixture();
    fixture
      ..write('test/none_test.dart', _test('none'))
      ..write('lib/generated.dart', 'int generated() => 1;\n')
      ..write('test/generates_test.dart', '''
import 'dart:io';
import 'package:fixture/generated.dart';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('generates', () async {
  recordRun('generates');
  expect(generated(), 1);
  final sink = File('lib/generated.dart').openWrite()..write('int gen');
  await sink.flush();
  await Future<void>.delayed(const Duration(milliseconds: 300));
  sink.write('erated() => 1;\\n');
  await sink.close();
});
''')
      ..write('test/setup_test.dart', r'''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

Future<void> main() async {
  await File('setup.json').writeAsString('$pid ${DateTime.now()}');
  await Future<void>.delayed(const Duration(milliseconds: 1200));
  test('setup', () => recordRun('setup'));
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('did not rerun, though ');
    fixture.runCounts();
    await Future<void>.delayed(const Duration(seconds: 6));
    expect(fixture.runCounts(), isEmpty, reason: watch.log);
    // Not after a change of its code or with Enter either.
    fixture.write('lib/generated.dart', 'int generated() => 1; // edited\n');
    await Future<void>.delayed(const Duration(seconds: 8));
    final runs = fixture.runCounts();
    expect(runs['generates'], inInclusiveRange(1, 2), reason: watch.log);
    expect(runs['setup'] ?? 0, lessThan(2), reason: watch.log);
    watch.send('');
    await Future<void>.delayed(const Duration(seconds: 8));
    expect(fixture.runCounts()['setup'], inInclusiveRange(1, 2), reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('Flutter: a file that a config reads once reruns all its tests', () async {
    final fixture = await Fixture.flutter('hottest_watch_reads_');
    addTearDown(fixture.dispose);
    fixture
      ..write('lib/runs.dart', Fixture.runsLibrary)
      ..write('config.json', '1')
      ..write('test/config/flutter_test_config.dart', '''
import 'dart:async';
import 'dart:io';

final config = File('config.json').readAsStringSync();

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  config.length;
  await testMain();
}
''');
    for (final file in ['config/a', 'config/b', 'none']) {
      fixture.write('test/${file}_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() => test('runs', () {
  // No file has this path on Windows.
  File('package:a/b.dart').existsSync();
  recordRun('$file');
});
''');
    }
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');
    fixture.runCounts();
    await _pause();
    fixture.write('config.json', '2');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'config/a': 1, 'config/b': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  }, skip: skipWithoutFlutter);

  test('declares a file again that read too much to tell', () async {
    final fixture = await _fixture();
    fixture
      ..write('failures/input.txt', '1')
      ..write('.tool/config', '1')
      ..write('test/none_test.dart', _test('none'))
      ..write('test/many_test.dart', r'''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  for (int i = 0; i < 2100; i++) {
    File('item$i');
  }
  if (File('.tool/config').readAsStringSync() == '2') {
    test('hidden', () => recordRun('hidden'));
  }
  if (File('failures/input.txt').readAsStringSync() == '2') {
    test('many', () => recordRun('many'));
  }
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    fixture.runCounts();
    await _pause();
    fixture.write('failures/input.txt', '2');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts(), {'many': 1}, reason: watch.log);
    await _pause();
    fixture.write('.tool/config', '2');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'many': 1, 'hidden': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('Flutter: updating a golden does not rerun its test', () async {
    final fixture = await Fixture.flutter('hottest_watch_reads_');
    addTearDown(fixture.dispose);
    fixture
      ..write('lib/runs.dart', Fixture.runsLibrary)
      ..write('test/flutter_test_config.dart', '''
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  autoUpdateGoldenFiles = true;
  await testMain();
}
''')
      ..write('input.txt', '1')
      ..write('test/golden_test.dart', '''
import 'dart:io';
import 'dart:typed_data';
import 'package:fixture/runs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('golden', () async {
    recordRun('golden');
    final image = Uint8List.fromList(File('input.txt').readAsBytesSync());
    await expectLater(image, matchesGoldenFile('image.png'));
  });
}
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 1);
    await watch.next('Watching ');
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(fixture.runCounts(), {'golden': 1}, reason: watch.log);
    for (final content in ['2', '3']) {
      fixture.write('input.txt', content);
      await watch.nextSummary(passed: 1);
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(fixture.runCounts(), {'golden': 1}, reason: watch.log);
      expect(File('${fixture.root}/test/image.png').readAsStringSync(), content);
    }
    expect(watch.log, isNot(contains('did not rerun')));
    // No test deletes its golden. Writing it again reruns nothing.
    fixture.delete('test/image.png');
    await watch.nextSummary(passed: 1);
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(fixture.runCounts(), {'golden': 1}, reason: watch.log);
    expect(File('${fixture.root}/test/image.png').readAsStringSync(), '3');
    expect(await watch.quit(), 0, reason: watch.log);
  }, skip: skipWithoutFlutter);

  test('Flutter: runs a golden test for its image, and loads the changed font of a config', () async {
    final fixture = await Fixture.flutter('hottest_watch_reads_');
    addTearDown(fixture.dispose);
    final fonts =
        '${File(File(flutterExecutable!).resolveSymbolicLinksSync()).parent.path}/cache/artifacts/material_fonts';
    final image = [
      137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 31, 21, //
      196, 137, 0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 0, 1, 0, 0, 5, 0, 1, 13, 10, 45, 180, 0, 0, 0, 0, 73, //
      69, 78, 68, 174, 66, 96, 130,
    ];
    fixture
      ..write('lib/runs.dart', Fixture.runsLibrary)
      ..write('test/golden_test.dart', '''
import 'dart:typed_data';
import 'package:fixture/runs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('golden', () async {
    recordRun('golden');
    await expectLater(Uint8List.fromList(const $image), matchesGoldenFile('image.png'));
  });
}
''')
      ..write('test/none_test.dart', '''
import 'package:fixture/runs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() => test('none', () => recordRun('none'));
''')
      ..write('test/fonts/flutter_test_config.dart', '''
import 'dart:async';
import 'dart:io';
import 'dart:ui';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  await loadFontFromList(File('fonts/font.ttf').readAsBytesSync(), fontFamily: 'Config');
  await testMain();
}
''')
      ..write('test/fonts/font_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:flutter_test/flutter_test.dart';

void main() => test('font', () => recordRun('font \$pid'));
''');
    void writeBytes(String path, List<int> bytes) => File('${fixture.root}/$path')
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    writeBytes('test/image.png', image);
    writeBytes('fonts/font.ttf', File('$fonts/Roboto-Regular.ttf').readAsBytesSync());
    final watch = await fixture.watch(['--workers=1', '--isolate-fonts']);
    await watch.nextSummary(passed: 3);
    await watch.next('Watching ');
    final fontRun = fixture.runCounts().keys.singleWhere((it) => it.startsWith('font'));

    // It writes the images of the failure next to it, which reruns nothing.
    writeBytes('test/image.png', [...image.sublist(0, image.length - 1), 131]);
    await watch.nextSummary(passed: 0, failed: 1);
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(fixture.runCounts().keys, ['golden'], reason: watch.log);
    writeBytes('test/image.png', image);
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts().keys, ['golden'], reason: watch.log);

    writeBytes('fonts/font.ttf', File('$fonts/Roboto-Bold.ttf').readAsBytesSync());
    await watch.nextSummary(passed: 1);
    final runs = fixture.runCounts().keys;
    expect(runs.single, allOf(startsWith('font'), isNot(fontRun)), reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  }, skip: skipWithoutFlutter);
}

Future<Fixture> _fixture() async {
  final fixture = await Fixture.dart('hottest_watch_reads_');
  addTearDown(fixture.dispose);
  fixture.write('lib/runs.dart', Fixture.runsLibrary);
  return fixture;
}

/// A test file whose test `<name> runs` records that it ran.
String _test(String name, {String body = ''}) {
  return '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() {
  test('$name runs', () async {
    recordRun('$name');
    $body
  });
}
''';
}

/// Until a save has a later time than the end of the run before. The time of a
/// file lags some milliseconds on Linux, and has only seconds on Windows.
Future<void> _pause() => Future<void>.delayed(Duration(milliseconds: Platform.isWindows ? 1100 : 100));
