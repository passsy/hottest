import 'dart:io';

import 'package:hottest/src/project/file_comments.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';

void main() {
  test('follows exports and escaped imports and reruns the failing file', () async {
    final fixture = await _fixture();
    fixture
      ..write('lib/a.dart', 'const value = 1;')
      ..write('lib/api.dart', r"export '\u0061.dart';")
      ..write('test/a_test.dart', '''
import 'package:fixture/api.dart';
import 'package:test/test.dart';

void main() => test('value', () => expect(value, 1));
''')
      ..write('test/b_test.dart', _pass);
    expect((await _run(fixture)).tests, {'value': passed, 'ok': passed});
    final same = await _run(fixture);
    expect(same.stdout, contains('nothing to run'), reason: same.combined);
    fixture.write('lib/a.dart', 'const value = 20;');
    for (int i = 0; i < 2; i++) {
      final result = await _run(fixture);
      expect(result.exitCode, 1, reason: result.combined);
      expect(result.tests, {'value': failed});
      expect(result.stdout, contains('1 of 2 tests fail'));
    }
  });

  test('reruns files that start isolates by URI, including through an import', () async {
    final fixture = await _fixture();
    void writePrograms(int value) {
      fixture
        ..write('tool/spawned.dart', '''
import 'dart:isolate';
void main(List<String> args, SendPort port) => port.send($value);
''')
        ..write('tool/server.dart', '''
import 'package:stream_channel/stream_channel.dart';
void hybridMain(StreamChannel<Object?> channel) => channel.sink.add($value);
''');
    }

    writePrograms(1);
    fixture
      ..write('test/ok_test.dart', _pass)
      ..write('test/spawn_test.dart', '''
import 'dart:isolate';
import 'package:test/test.dart';

void main() => test('spawn', () async {
  final port = ReceivePort();
  await Isolate.spawnUri(Uri.base.resolve('tool/spawned.dart'), [], port.sendPort);
  expect(await port.first, 1);
});
''')
      ..write('lib/helper.dart', '''
import 'package:test/test.dart';

Future<Object?> message() => spawnHybridUri('/tool/server.dart').stream.first;
''')
      ..write('test/hybrid_test.dart', '''
import 'package:fixture/helper.dart';
import 'package:test/test.dart';

void main() => test('hybrid', () async => expect(await message(), 1));
''');
    final first = await _run(fixture);
    expect(first.tests, {'spawn': passed, 'hybrid': passed, 'ok': passed}, reason: first.combined);
    writePrograms(2);
    final next = await _run(fixture);
    expect(next.tests, {'spawn': failed, 'hybrid': failed}, reason: next.combined);
  });

  test('skips a file that uses a temporary directory outside the project', () async {
    final fixture = await _fixture();
    fixture.write('test/temp_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('temp', () {
  final temp = Directory.systemTemp.createTempSync();
  addTearDown(temp.deleteSync);
  expect(temp.existsSync(), isTrue);
  expect(FileSystemEntity.identicalSync(temp.path, temp.path), isTrue);
});
''');
    final first = await _run(fixture);
    expect(first.tests, {'temp': passed}, reason: first.combined);
    final next = await _run(fixture);
    expect(next.stdout, contains('nothing to run'), reason: next.combined);
  });

  test('a setUpAll timeout blocks its tests and invalidates the file', () async {
    final fixture = await _fixture();
    const file = 'test/timeout_setup_test.dart';
    fixture.write(file, '''
@Timeout(Duration(milliseconds: 100))
library;

import 'dart:async';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  setUpAll(() async {
    if (Platform.environment.containsKey('HANG_SETUP')) await Completer<void>().future;
  });
  test('first', () {});
  test('second', () {});
}
''');
    const args = ['--workers=1', '--skip-unchanged'];
    final run = await fixture.run(args, extraEnvironment: {'HANG_SETUP': '1'});
    expect(run.exitCode, 1, reason: run.combined);
    expect(run.stdout, contains('timed out'), reason: run.combined);
    expect(run.stdout, contains('2 tests not run'));
    expect(run.tests, {
      '(setUpAll)': failed,
      'first': (result: 'success', skipped: true),
      'second': (result: 'success', skipped: true),
    });
    final repaired = await fixture.run(args);
    expect(repaired.tests, {'first': passed, 'second': passed}, reason: repaired.combined);
    expect((await fixture.run(args)).stdout, contains('nothing to run'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a failing tearDownAll fails again after the test passed', () async {
    final fixture = await _fixture();
    fixture.write('test/cleanup_test.dart', '''
import 'package:test/test.dart';

void main() {
  tearDownAll(() => fail('cleanup failed'));
  test('ok', () {});
}
''');
    if (Platform.isWindows) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    final watch = await fixture.watch(['--workers=1', '--skip-unchanged']);
    expect(await watch.nextSummary(passed: 1, failed: 1), contains('1 tearDownAll failed'), reason: watch.log);
    expect(await watch.quit(), 0);
    for (int i = 0; i < 2; i++) {
      final result = await _run(fixture);
      expect(result.exitCode, 1, reason: result.combined);
      expect(result.tests, {'ok': passed, '(tearDownAll)': failed}, reason: result.combined);
    }
  });

  test('an unused read links a CLI input in main, setup and test bodies', () async {
    final fixture = await _fixture();
    fixture.write('tool/read.dart', '''
import 'dart:io';
void main(List<String> args) => stdout.write(File(args.single).readAsStringSync());
''');
    for (final (i, phase) in ['main', 'setUp', 'setUpAll', 'test'].indexed) {
      final sync = 'sync$i.yaml';
      final async = 'async$i.yaml';
      fixture
        ..write(sync, 'ok')
        ..write(async, 'ok')
        ..write('test/${phase}_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

Future<void> link() async {
  File('$sync').readAsBytesSync();
  await File('$async').readAsBytes();
}

Future<void> main() async {
  ${switch (phase) {
          'main' => 'await link();',
          'test' => '',
          _ => '$phase(link);',
        }}
  test('$phase', () async {
    ${phase == 'test' ? 'await link();' : ''}
    final result = await Process.run(Platform.resolvedExecutable, ['tool/read.dart', '$async']);
    expect(result.stdout, 'ok');
  });
}
''');
    }
    final first = await _run(fixture);
    expect(first.exitCode, 0, reason: first.combined);
    final same = await _run(fixture);
    expect(same.stdout, contains('nothing to run'), reason: same.combined);
    for (int i = 0; i < 4; i++) {
      fixture.write('sync$i.yaml', 'edited');
    }
    final sync = await _run(fixture);
    expect(sync.tests, hasLength(4), reason: sync.combined);
    for (int i = 0; i < 4; i++) {
      fixture.write('async$i.yaml', 'edited');
    }
    final changed = await _run(fixture);
    expect(changed.exitCode, 1, reason: changed.combined);
    expect(changed.tests, {
      for (final phase in ['main', 'setUp', 'setUpAll', 'test']) phase: failed,
    });
  });

  test('a deleted parent segment cannot be normalized away', () async {
    final fixture = await _fixture();
    fixture
      ..write('sub/placeholder', '')
      ..write('d.txt', 'ok')
      ..write('test/traversal_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('read', () => expect(File('sub/../d.txt').readAsStringSync(), 'ok'));
''');
    expect((await _run(fixture)).tests, {'read': passed});
    Directory('${fixture.root}/sub').deleteSync(recursive: true);
    final changed = await _run(fixture);
    expect(changed.tests, {'read': failed}, reason: changed.combined);
  }, testOn: 'posix');

  test('a file that a symlink outside the project leads to counts', () async {
    final fixture = await _fixture();
    final temp = Directory.systemTemp.createTempSync('hottest_link_');
    addTearDown(() => temp.deleteSync(recursive: true));
    Link('${temp.path}/project').createSync(fixture.root);
    fixture
      ..write('d.txt', 'ok')
      ..write('test/read_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('read', () => expect(File('${temp.path}/project/d.txt').readAsStringSync(), 'ok'));
''');
    expect((await _run(fixture)).tests, {'read': passed});
    fixture.write('d.txt', 'changed');
    final changed = await _run(fixture);
    expect(changed.tests, {'read': failed}, reason: changed.combined);
  }, testOn: 'posix');

  test('opted out files, links and listings always run', () async {
    final fixture = await _fixture();
    fixture
      ..write('test/opt_out_test.dart', '${FileComment.noSkipUnchanged.text}\n$_pass')
      ..write('test/link_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('link', () => expect(Link('link').targetSync(), 'd.txt'));
''')
      ..write('test/list_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('list', () => expect(Directory('test').listSync(), isNotEmpty));
''')
      ..write('d.txt', 'ok');
    final link = Link('${fixture.root}/link')..createSync('d.txt');
    expect((await _run(fixture)).exitCode, 0);
    link.updateSync('./d.txt');
    final next = await _run(fixture);
    expect(next.tests, {'ok': passed, 'link': failed, 'list': passed}, reason: next.combined);
  }, testOn: 'posix');

  for (final isolation in ['file', 'test']) {
    test('a tearDownAll timeout fails and is rerun with --isolation=$isolation', () async {
      final fixture = await _fixture();
      const file = 'test/teardown_timeout_test.dart';
      fixture.write(file, '''
@Timeout(Duration(milliseconds: 300))
library;

import 'dart:async';
import 'dart:io';
import 'package:test/test.dart';

void main() {
  tearDownAll(() async {
    if (Platform.environment.containsKey('HANG_TEARDOWN')) {
      final attempted = File('build/teardown_started');
      if (!attempted.existsSync()) {
        attempted.writeAsStringSync('');
        await Completer<void>().future;
      }
    }
  });
  test('body passes', () {});
}
''');
      final args = ['--workers=1', '--skip-unchanged', '--isolation=$isolation'];
      final timedOut = await fixture.run(args, extraEnvironment: {'HANG_TEARDOWN': '1'});
      expect(timedOut.exitCode, 1, reason: timedOut.combined);
      expect(timedOut.suites, contains(file));
      expect(timedOut.stdout, contains('✗ $file "(tearDownAll)"'));
      expect(timedOut.stdout, contains('tearDownAll timed out'));
      expect(timedOut.tests, {'body passes': passed, '(tearDownAll)': failed});

      final repaired = await fixture.run(args);
      expect(repaired.exitCode, 0, reason: repaired.combined);
      expect(repaired.tests, {'body passes': passed});
      final unchanged = await fixture.run(args);
      expect(unchanged.stdout, contains('nothing to run'), reason: unchanged.combined);
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('a plain failure invalidates a pass without installing overrides', () async {
    final fixture = await _fixture();
    fixture.write('test/plain_test.dart', '''
import 'dart:io';
import 'dart:isolate';
import 'package:test/test.dart';

void main() => test('plain', () async {
  final dir = Directory.current;
  expect(await Isolate.run(() => dir.existsSync()), isTrue);
  if (Platform.environment['FAIL'] == 'plain') {
    expect(IOOverrides.current, isNull);
  }
  if (Platform.environment.containsKey('FAIL')) {
    fail('plain failure');
  }
});
''');
    expect((await _run(fixture)).exitCode, 0);
    expect((await _run(fixture)).stdout, contains('nothing to run'));
    final plain = await fixture.run(['--name=plain'], extraEnvironment: {'FAIL': 'plain'});
    expect(plain.exitCode, 1, reason: plain.combined);
    expect(plain.stdout, contains('plain failure'));
    final next = await fixture.run(['--skip-unchanged'], extraEnvironment: {'FAIL': 'again'});
    expect(next.tests, {'plain': failed}, reason: next.combined);
    expect(next.stdout, contains('plain failure'));
  });

  test('a crash in a plain or --skip-unchanged run invalidates the pass of only that file', () async {
    final fixture = await _fixture();
    fixture
      ..write('test/crash_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('crash', () {
  final marker = Platform.environment['CRASH_ONCE'];
  if (marker != null && !File(marker).existsSync()) {
    File(marker).createSync();
    exit(3);
  }
});
''')
      ..write('test/ok_test.dart', _pass);
    const isolation = '--isolation=test';
    expect((await _run(fixture, [isolation])).exitCode, 0);
    expect((await _run(fixture, [isolation])).stdout, contains('nothing to run'));
    final marker = File('${fixture.temp.path}/crashed');
    final environment = {'CRASH_ONCE': marker.path};
    final plain = await fixture.run([isolation], extraEnvironment: environment);
    expect(plain.tests, {'crash': passed, 'ok': passed}, reason: plain.combined);
    expect(marker.existsSync(), isTrue);

    marker.deleteSync();
    final retry = await fixture.run(['--skip-unchanged', isolation], extraEnvironment: environment);
    expect(retry.tests, {'crash': passed}, reason: retry.combined);
    expect(marker.existsSync(), isTrue);

    final next = await _run(fixture, [isolation]);
    expect(next.tests, {'crash': passed}, reason: next.combined);
  });

  test('a pass with a filter never clears an order-dependent failure', () async {
    final fixture = await _fixture();
    fixture.write('test/it_test.dart', '''
import 'package:test/test.dart';

bool first = true;
void main() {
  test('one', () => first = false);
  test('two', () => expect(first, isTrue));
}
''');
    expect((await _run(fixture)).exitCode, 1);
    expect((await _run(fixture, ['--name=two'])).tests, {'two': passed});
    expect((await _run(fixture, ['--name=two'])).stdout, contains('nothing to run'));
    expect((await _run(fixture)).exitCode, 1);
  });

  test('watch reports a failure in a path with spaces next to a reused pass', () async {
    final fixture = await _fixture();
    fixture.write('test/ok_test.dart', _pass);
    expect((await _run(fixture)).exitCode, 0);
    fixture.write('test/a b_test.dart', '''
import 'package:test/test.dart';
void main() => test('test/ok_test.dart ok', () => fail('visible'));
''');
    if (Platform.isWindows) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    final watch = await fixture.watch(['--workers=1', '--skip-unchanged']);
    final line = await watch.next('  done: ');
    expect(line, contains('1 of 2 tests fail'), reason: watch.log);
    expect(watch.log, contains('skipped 1 unchanged test file'));
    expect(watch.log, contains('test/a b_test.dart'));
    final failure = RegExp(r'build/hottest/failures/\S+\.log').firstMatch(watch.log)![0]!;
    expect(File('${fixture.root}/$failure').readAsStringSync(), contains('visible'));
    expect(watch.log, isNot(contains('The change affects no test')));
    expect(await watch.quit(), 0);
    final next = await _run(fixture);
    expect(next.exitCode, 1, reason: next.combined);
    expect(next.suites, {'test/a b_test.dart'});
  });

  test('watch runs the whole selection when declarations are ambiguous', () async {
    final fixture = await _fixture();
    fixture.write('test/ok_test.dart', _pass);
    expect((await _run(fixture)).exitCode, 0);
    fixture.write('test/duplicate_test.dart', '''
import 'package:test/test.dart';
void main() {
  test('same', () {});
  test('same', () => fail('second'));
}
''');
    if (Platform.isWindows) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    final watch = await fixture.watch(['--workers=1', '--skip-unchanged']);
    final line = await watch.next('  done: ');
    expect(line, contains('1 of 3 tests fail'), reason: watch.log);
    expect(line, contains('2 passed'));
    expect(watch.log, isNot(contains('unchanged test file')));
    expect(await watch.quit(), 0);
  });

  test('watch restores a skipped read and invalidates on rerun', () async {
    final fixture = await _fixture();
    fixture
      ..write('d.txt', 'ok')
      ..write('test/data_test.dart', '''
import 'dart:io';
import 'package:test/test.dart';

void main() => test('data', () => expect(File('d.txt').readAsStringSync(), 'ok'));
''');
    expect((await _run(fixture)).exitCode, 0);
    final watch = await fixture.watch(['--workers=1', '--skip-unchanged']);
    expect(await watch.next('  done: '), contains('nothing to run'), reason: watch.log);
    await watch.next('Watching ');
    fixture.write('d.txt', 'changed');
    await watch.nextSummary(passed: 0, failed: 1);
    expect(await watch.quit(), 0);
    fixture.write('d.txt', 'ok');
    expect((await _run(fixture)).tests, {'data': passed});
  });
}

const _pass = "import 'package:test/test.dart';\nvoid main() => test('ok', () {});";

Future<RunOutcome> _run(Fixture fixture, [List<String> args = const []]) async {
  // Windows file times are rounded to whole seconds. A fixture created in
  // this tick is deliberately too recent to be saved after compilation.
  if (Platform.isWindows && !File('${fixture.root}/build/hottest/results.json').existsSync()) {
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  return fixture.run(['--workers=1', '--skip-unchanged', ...args]);
}

Future<Fixture> _fixture() async {
  final fixture = await Fixture.dart('hottest_skip_');
  addTearDown(fixture.dispose);
  return fixture;
}
