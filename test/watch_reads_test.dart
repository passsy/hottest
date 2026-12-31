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
    expect(watch.log, contains('fixtures/user.json changed'));
    expect(watch.log, contains('(1 of 6 test files)'));

    await _pause();
    // An editor can write a backup next to it.
    fixture
      ..write('fixtures/all/two.txt~', '2')
      ..write('fixtures/all/two.txt', '2');
    await expectRuns('list');
    expect(watch.log, contains('File in fixtures/all/ changed'));
    await _pause();
    fixture.write('fixtures/all/one.txt', '2');
    await expectRuns('list');
    await _pause();
    fixture.delete('fixtures/all/one.txt');
    await expectRuns('list');
    await _pause();
    fixture.write('fixtures/deep/er/one.txt', '2');
    await expectRuns('tree');
    expect(watch.log, contains('File in fixtures/deep/ changed'));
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

  test('notices saves in a directory that was replaced by a copy', () async {
    final fixture = await _fixture();
    fixture
      ..write('fixtures/users/one.json', '1')
      ..write('test/none_test.dart', Fixture.quietTest())
      ..write('test/json_test.dart', _test('json', body: "File('fixtures/users/one.json').readAsStringSync();"));
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    for (final (index, path) in ['fixtures/users', 'fixtures'].indexed) {
      await _pause();
      Directory('${fixture.root}/$path').renameSync('${fixture.temp.path}/moved$index');
      fixture.write('fixtures/users/one.json', '1');
      await watch.settle();
      fixture.write('fixtures/users/one.json', '2');
      expect(await watch.settle(), {'json': 1}, reason: watch.log);
      fixture.write('fixtures/users/one.json', '1');
      expect(await watch.settle(), {'json': 1}, reason: watch.log);
    }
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

Future<void> main() async {
  cases.length;
  File('build/declaring').writeAsStringSync('');
  // Until the save during the start of the session.
  while (!File('build/saved').existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  for (final name in cases) {
    test(name, () => recordRun(name as String));
  }
}
''');
    final watch = await fixture.watch(['--workers=1']);
    final waited = Stopwatch()..start();
    while (!File('${fixture.root}/build/declaring').existsSync()) {
      expect(waited.elapsed, lessThan(const Duration(seconds: 60)), reason: watch.log);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    // Nothing watches the file yet.
    await _pause();
    fixture
      ..write('test/cases.json', '["early"]')
      ..write('build/saved', '');
    await watch.next('test/cases.json changed');
    await watch.nextSummary(passed: 1);
    expect(fixture.runCounts()['early'], 1, reason: watch.log);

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

  test('settles when a test replaces a directory it lists on every run', () async {
    final fixture = await _fixture();
    fixture
      ..write('fixtures/initial.txt', '')
      ..write('test/none_test.dart', Fixture.quietTest())
      ..write(
        'test/list_test.dart',
        _test(
          'list',
          body: r'''
    final directory = Directory('fixtures');
    directory.listSync();
    directory.deleteSync(recursive: true);
    directory.createSync();
    File('fixtures/${DateTime.now().microsecondsSinceEpoch}.txt').writeAsStringSync('');
''',
        ),
      );
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2, states: const ['done', 'outdated']);
    await watch.settle();
    // Replace it again now that the directory itself has a watch.
    await _pause();
    fixture.write('fixtures/added.txt', '');
    expect(await watch.settle(), {'list': isPositive}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test(
    'settles when a test swaps a directory it lists on every run',
    () async {
      final fixture = await _fixture();
      fixture
        ..write('swapped/a.txt', 'a')
        ..write('build/other/b.txt', 'b')
        ..write('test/none_test.dart', Fixture.quietTest())
        ..write(
          'test/swap_test.dart',
          _test(
            'swap',
            // The files keep the times from before the run.
            body: '''
    Directory('swapped').listSync();
    Directory('swapped').renameSync('build/next');
    Directory('build/other').renameSync('swapped');
    Directory('build/next').renameSync('build/other');
''',
          ),
        );
      final watch = await fixture.watch(['--workers=1']);
      await watch.nextSummary(passed: 2, states: const ['done', 'outdated']);
      await watch.settle();
      // Swap it again now that the directory itself has a watch.
      await _pause();
      fixture.write('swapped/added.txt', '');
      expect(await watch.settle(), {'swap': isPositive}, reason: watch.log);
      expect(await watch.quit(), 0, reason: watch.log);
    },
    skip: Platform.isWindows ? 'A renamed directory keeps its times there, so its test reruns forever.' : null,
  );

  test('stops rerunning a test that changes what it reads', () async {
    final fixture = await _fixture();
    fixture
      ..write('input.json', '0')
      ..write('test/none_test.dart', Fixture.quietTest())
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
    await watch.nextSummary(passed: 3, states: const ['done', 'outdated']);
    // Once more, as a save during the run looks the same.
    await watch.nextSummary(passed: 2);
    await watch.next('did not rerun, though out');
    expect(await watch.settle(), {'unique': 2, 'writes': 2}, reason: watch.log);

    // A save outside a run still counts.
    await _pause();
    fixture.write('input.json', '1');
    await watch.nextSummary(passed: 1);
    await watch.next('test/writes_test.dart did not rerun, though out.json changed while tests ran.');
    expect(await watch.settle(), {'writes': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('a test that writes the same code again reruns nothing', () async {
    final fixture = await _fixture();
    fixture
      ..write('test/none_test.dart', Fixture.quietTest())
      ..write('lib/generated.dart', 'int generated() => 1;\n')
      ..write('test/generates_test.dart', '''
import 'dart:io';
import 'package:fixture/generated.dart';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

void main() => test('generates', () async {
  recordRun('generates');
  expect(generated(), 1);
  // The same code, but in parts.
  final sink = File('lib/generated.dart').openWrite()..write('int gen');
  await sink.flush();
  await Future<void>.delayed(const Duration(milliseconds: 200));
  sink.write('erated() => 1;\\n');
  await sink.close();
});
''');
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    // The first run of a session is compared with the compiled code anyway.
    fixture.runCounts();
    watch.send('');
    await watch.nextSummary(passed: 2);
    expect(await watch.settle(), {'generates': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('waits for a program that compiles', () async {
    final fixture = await _fixture();
    fixture
      ..write('input.txt', '0')
      ..write('test/reads_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
import 'package:test/test.dart';

final input = File('input.txt').readAsStringSync();

void main() => test('reads \$input', () => recordRun('reads \$input'));
''')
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
    expect(fixture.runCounts(), {'reads 1': 1, 'none': 1}, reason: watch.log);

    // Enter declares the tests again too, with what changed meanwhile.
    await _pause();
    fixture.write('test/none_test.dart', 'void main() => nothing;\n');
    await watch.next('compile failed');
    await _pause();
    fixture.write('input.txt', '2');
    await watch.next('compile failed');
    watch.send('');
    await watch.nextSummary(passed: 2);
    expect(fixture.runCounts(), {'reads 2': 1, 'none': 1}, reason: watch.log);
    expect(await watch.quit(), 0, reason: watch.log);
  });

  test('finds a file read through symlinks, also when they lead to another place', () async {
    final fixture = await _fixture();
    fixture
      ..write('one/data.txt', '1')
      ..write('two/data.txt', '2')
      ..write('test/none_test.dart', Fixture.quietTest())
      ..write(
        'test/reads_test.dart',
        _test('reads', body: "recordRun(File('fixtures/link/data.txt').readAsStringSync());"),
      );
    Link('${fixture.root}/middle').createSync('one');
    Link('${fixture.root}/fixtures/link').createSync('../middle', recursive: true);
    final watch = await fixture.watch(['--workers=1']);
    await watch.nextSummary(passed: 2);
    await watch.next('Watching ');
    // macOS reports the new symlinks to a watch that starts right after.
    await watch.settle();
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
    // Reruns what a change of before still causes.
    fixture
      ..runCounts()
      ..write('.tool/read.txt', '2');
    await watch.next('  (filter: ');
    fixture.runCounts();
    await _pause();
    for (final content in ['3', '4']) {
      fixture
        ..write('.tool/state', content)
        ..write('.tool/.lock/owner', content)
        ..write('.lock/owner', content);
      Directory('${fixture.root}/.lock').deleteSync(recursive: true);
      await _pause();
      // Changes are handled in order, so this would rerun the others too.
      fixture.write('.tool/read.txt', content);
      await watch.nextSummary(passed: 1);
      expect(fixture.runCounts(), {'hidden': 1}, reason: watch.log);
      await _pause();
    }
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

  test('Flutter: configs, goldens and fonts', () async {
    final fixture = await Fixture.flutter('hottest_watch_reads_');
    addTearDown(fixture.dispose);
    final fonts =
        '${File(File(flutterExecutable!).resolveSymbolicLinksSync()).parent.path}/cache/artifacts/material_fonts';
    final image = [
      137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 31, 21, //
      196, 137, 0, 0, 0, 13, 73, 68, 65, 84, 120, 156, 99, 0, 1, 0, 0, 5, 0, 1, 13, 10, 45, 180, 0, 0, 0, 0, 73, //
      69, 78, 68, 174, 66, 96, 130,
    ];
    const flutterTest = "import 'package:flutter_test/flutter_test.dart';";
    fixture
      ..write('lib/runs.dart', Fixture.runsLibrary)
      ..write('test/none_test.dart', Fixture.quietTest(package: 'flutter_test/flutter_test.dart'))
      ..write('config.json', '1')
      ..write('test/config/flutter_test_config.dart', '''
import 'dart:async';
import 'dart:io';

final config = File('config.json').readAsStringSync();

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  config.length;
  await testMain();
}
''')
      ..write('input.txt', '1')
      ..write('test/update/flutter_test_config.dart', '''
import 'dart:async';
$flutterTest

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  autoUpdateGoldenFiles = true;
  await testMain();
}
''')
      ..write('test/update/update_test.dart', '''
import 'dart:io';
import 'dart:typed_data';
import 'package:fixture/runs.dart';
$flutterTest

void main() => test('update', () async {
  recordRun('update');
  final image = Uint8List.fromList(File('input.txt').readAsBytesSync());
  await expectLater(image, matchesGoldenFile('updated.png'));
});
''')
      ..write('test/golden_test.dart', '''
import 'dart:typed_data';
import 'package:fixture/runs.dart';
$flutterTest

void main() => test('golden', () async {
  recordRun('golden');
  await expectLater(Uint8List.fromList(const $image), matchesGoldenFile('image.png'));
});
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
$flutterTest

void main() => test('font', () => recordRun('font \$pid'));
''');
    for (final file in ['a', 'b']) {
      fixture.write('test/config/${file}_test.dart', '''
import 'dart:io';
import 'package:fixture/runs.dart';
$flutterTest

void main() => test('$file', () {
  // No file has this path on Windows.
  File('package:a/b.dart').existsSync();
  recordRun('$file');
});
''');
    }
    void writeBytes(String path, List<int> bytes) => File('${fixture.root}/$path')
      ..createSync(recursive: true)
      ..writeAsBytesSync(bytes);
    writeBytes('test/image.png', image);
    writeBytes('fonts/font.ttf', File('$fonts/Roboto-Regular.ttf').readAsBytesSync());
    final watch = await fixture.watch(['--workers=1', '--isolate-fonts']);
    // The golden that the first run writes can make it outdated on Windows.
    await watch.nextSummary(passed: 6, states: const ['done', 'outdated']);
    await watch.next('Watching ');
    final fontRun = fixture.runCounts().keys.singleWhere((it) => it.startsWith('font'));
    // Nothing for the golden that the first run wrote.
    expect(await watch.settle(), isEmpty, reason: watch.log);

    // It writes the images of the failure next to it, which reruns nothing.
    writeBytes('test/image.png', [...image.sublist(0, image.length - 1), 131]);
    await watch.nextSummary(passed: 0, failed: 1);
    // Twice, hottest rechecks a failure.
    expect((await watch.settle()).keys, ['golden'], reason: watch.log);
    writeBytes('test/image.png', image);
    await watch.nextSummary(passed: 1);
    expect(await watch.settle(), {'golden': 1}, reason: watch.log);

    writeBytes('fonts/font.ttf', File('$fonts/Roboto-Bold.ttf').readAsBytesSync());
    await watch.nextSummary(passed: 1);
    final runs = (await watch.settle()).keys;
    expect(runs.single, allOf(startsWith('font'), isNot(fontRun)), reason: watch.log);

    fixture.write('input.txt', '2');
    await watch.nextSummary(passed: 1);
    expect(await watch.settle(), {'update': 1}, reason: watch.log);
    expect(File('${fixture.root}/test/update/updated.png').readAsStringSync(), '2');

    fixture.write('config.json', '2');
    await watch.nextSummary(passed: 2);
    expect(await watch.settle(), {'a': 1, 'b': 1}, reason: watch.log);
    expect(watch.log, isNot(contains('did not rerun')));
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
