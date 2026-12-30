// A cold compile of a Flutter test takes longer than the default 30s on CI.
@Timeout.factor(4)
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/session.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:test/test.dart';

import 'src/e2e.dart';
import 'src/hottest_binary.dart';

/// Several hottest at once in one project.
void main() {
  test('test scopes overlap in the file or folder that is in both', () {
    String? overlap(Set<String> a, Set<String> b, {Set<String> excludes = const {}}) {
      final first = TestScope(a, excludes);
      final second = TestScope(b);
      expect(first.overlap(second), second.overlap(first));
      return first.overlap(second);
    }

    expect(overlap({'test/a_test.dart'}, {'test/b_test.dart'}), isNull);
    expect(overlap({'test/login'}, {'test/cart'}), isNull);
    expect(overlap({'test/login'}, {'test/login_form'}), isNull);
    expect(overlap({'test/a_test.dart'}, {'test/a_test.dart'}), 'test/a_test.dart');
    expect(overlap({'test/login'}, {'test/login/form_test.dart'}), 'test/login/form_test.dart');
    expect(overlap({'e2e', 'test'}, {'tool', 'test/cart'}), 'test/cart');
    expect(overlap({'test'}, {'test/a_test.dart'}, excludes: {'test/a_test.dart'}), isNull);
  });

  test('two runs that start at once each run their own test file', () async {
    final fixture = await Fixture.dart('hottest_two_runs_');
    addTearDown(fixture.dispose);
    for (final name in ['a', 'b']) {
      fixture.write('test/${name}_test.dart', _failing(name));
    }
    final runs = await Future.wait([
      for (final name in ['a', 'b']) fixture.runLocal(['--workers=1', 'test/${name}_test.dart']),
    ]);
    for (final (index, name) in ['a', 'b'].indexed) {
      final output = '${runs[index].stdout}';
      expect(runs[index].exitCode, 1, reason: '$output${runs[index].stderr}');
      expect(output, contains(RegExp('^✗ 1 failed  ✓ 1 passed', multiLine: true)));
      expect(File('${fixture.root}/${_logIn(output)}').readAsStringSync(), contains('$name is broken'));
    }
    // A kernel takes a few hundred megabytes in a Flutter app.
    expect(File('${fixture.root}/build/hottest/entry-2.dill').existsSync(), isFalse);
  });

  test('two watches of different files work side by side, a third one of the same file is refused', () async {
    final fixture = await Fixture.dart('hottest_two_watches_');
    addTearDown(fixture.dispose);
    for (final name in ['a', 'b', 'c']) {
      fixture.write('test/${name}_test.dart', _failing(name));
    }
    final [a, b] = await Future.wait([
      for (final name in ['a', 'b']) fixture.watch(['--workers=1', 'test/${name}_test.dart']),
    ]);
    await Future.wait([
      for (final watch in [a, b]) watch.nextSummary(passed: 1, failed: 1),
    ]);
    await Future.wait([
      for (final watch in [a, b]) watch.next('Watching '),
    ]);
    final logs = [
      for (final watch in [a, b]) File('${fixture.root}/${_logIn(watch.log)}'),
    ];

    final refused = await fixture.runLocal(['--workers=1', '--watch', 'test']);
    expect(refused.exitCode, 64, reason: '${refused.stdout}');
    expect(refused.stderr, contains(RegExp(r'^test/[ab]_test\.dart is already watched by another hottest \(pid \d+')));

    final run = await fixture.runLocal(['--workers=1', 'test/c_test.dart']);
    expect(run.exitCode, 1, reason: '${run.stderr}');
    logs.add(File('${fixture.root}/${_logIn('${run.stdout}')}'));
    expect([for (final log in logs) log.existsSync()], [true, true, true]);

    final watched = logs.first.readAsStringSync();
    final mixed = await fixture.runLocal(['--workers=1']);
    expect(mixed.exitCode, 1, reason: '${mixed.stdout}${mixed.stderr}');
    expect(mixed.stdout, contains('a is broken'));
    expect(mixed.stdout, contains(_logIn('${run.stdout}')));
    expect(logs.first.readAsStringSync(), watched);

    fixture.write('test/a_test.dart', _failing('a').replaceFirst('throw', '// throw'));
    await a.nextSummary(passed: 2);
    fixture.write('test/b_test.dart', _failing('b').replaceFirst('throw', '// throw'));
    await b.nextSummary(passed: 2);
    expect([for (final log in logs) log.existsSync()], [false, false, true]);

    fixture.write('test/c_test.dart', _failing('c').replaceFirst('throw', '// throw'));
    final all = await fixture.runLocal(['--workers=1']);
    expect(all.exitCode, 0, reason: '${all.stdout}${all.stderr}');
    expect(all.stdout, contains('✓ 6 passed'));
    expect(Directory('${fixture.root}/build/hottest/failures').listSync(), isEmpty);
  });

  test('a killed watch leaves its tests free for another watch, but not its defines', () async {
    final fixture = await Fixture.dart('hottest_killed_watch_');
    addTearDown(fixture.dispose);
    fixture.write('test/a_test.dart', '''
import 'package:test/test.dart';
const feature = bool.fromEnvironment('FEATURE');
void main() {
  test('a fails with the feature', () => expect(feature, isFalse));
  test('a fails without the feature', () => expect(feature, isTrue));
}
''');
    final first = await fixture.watch(['--workers=1', '--dart-define=FEATURE=true']);
    await first.next('Watching ');
    final log = File('${fixture.root}/${_logIn(first.log)}');
    expect(log.path, contains('a_fails_with_the_feature'));
    expect(log.existsSync(), isTrue);
    await first.signal(ProcessSignal.sigkill);

    // Where hottest 0.4.0 left it, for any defines.
    final build = Directory('${fixture.root}/build/hottest');
    build
        .listSync()
        .whereType<File>()
        .firstWhere((it) => it.path.contains('watch_') && it.path.endsWith('.dill'))
        .copySync('${build.path}/watch.dill');
    final reload = File('${build.path}/watch_1.dill.reload-0.dill')..createSync();

    final second = await fixture.watch(['--workers=1']);
    await second.next('Watching ');
    expect(_logIn(second.log), contains('a_fails_without_the_feature'));
    expect(second.log, contains(RegExp('✗ 1 failed  ✓ 1 passed')));
    expect(log.existsSync(), isFalse);
    expect(reload.existsSync(), isFalse);
  });

  test('two runs that start at once bundle the assets once', tags: 'flutter', skip: skipWithoutFlutter, () async {
    final fixture = await Fixture.flutter('hottest_two_flutter_runs_');
    addTearDown(fixture.dispose);
    final pubspec = File('${fixture.root}/pubspec.yaml');
    fixture
      ..write('pubspec.yaml', '${pubspec.readAsStringSync()}flutter:\n  assets:\n    - assets/data.txt\n')
      ..write('assets/data.txt', 'bundled')
      // A known source even with the one-second file times of Windows.
      ..write('build/unit_test_assets/assets/data.txt', 'old');
    pubspec.setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 5)));
    for (final name in ['a', 'b']) {
      fixture.write('test/${name}_test.dart', '''
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
void main() => testWidgets('$name', (tester) async {
  expect(await rootBundle.loadString('assets/data.txt'), 'bundled');
});
''');
    }
    final runs = await Future.wait([
      for (final name in ['a', 'b']) fixture.runLocal(['--workers=1', '--verbose', 'test/${name}_test.dart']),
    ]);
    for (final run in runs) {
      expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
      expect(run.stdout, contains('✓ 1 passed'));
    }
    expect(
      runs.map((run) => run.stdout),
      unorderedEquals([contains('assets (parallel)'), contains('assets (cached)')]),
    );
  });

  test(
    'a killed run whose compiler finishes later does not replace the newer kernel',
    skip: Platform.isWindows ? 'Wrapped SDK uses symlinks and a shell script.' : false,
    () async {
      final fixture = await Fixture.dart('hottest_killed_compile_');
      addTearDown(fixture.dispose);
      for (final name in ['a', 'b']) {
        fixture.write('test/${name}_test.dart', _passing(name));
      }

      // A wrapped Dart SDK whose first compile builds the passing kernel,
      // then waits to write --output-dill until after the next run finishes.
      final gate = Directory('${fixture.temp.path}/gate')..createSync();
      final hold = File('${gate.path}/hold')..createSync();
      final started = File('${gate.path}/started');
      final release = File('${gate.path}/release');
      final sdk = _wrappedDartSdk(fixture.temp, hold: hold, started: started, release: release);

      int? orphanPid;
      addTearDown(() {
        if (!release.existsSync()) {
          release.createSync();
        }
        if (orphanPid case final pid? when isProcessRunning(pid)) {
          Process.killPid(pid, ProcessSignal.sigkill);
        }
      });

      final common = ['--dart-sdk=${sdk.path}', '--workers=1'];
      final killed = await Process.start(
        Platform.resolvedExecutable,
        ['--packages=${HottestBinary.packages}', fixture.hottest, ...common],
        workingDirectory: fixture.root,
        environment: fixture.localEnvironment,
        includeParentEnvironment: false,
      );
      unawaited(killed.stdout.drain<void>());
      unawaited(killed.stderr.drain<void>());

      final waited = Stopwatch()..start();
      while (!started.existsSync()) {
        if (waited.elapsed > const Duration(seconds: 30)) {
          killed.kill(ProcessSignal.sigkill);
          fail('Wrapped compiler did not reach the compile gate.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      orphanPid = int.parse(started.readAsStringSync().trim());
      expect(isProcessRunning(orphanPid), isTrue);

      // Kill only hottest, leaving its frontend server alive.
      killed.kill(ProcessSignal.sigkill);
      await killed.exitCode;
      expect(isProcessRunning(orphanPid), isTrue);

      // Break one test and run only that file: it compiles and fails.
      fixture.write('test/a_test.dart', _failing('a'));
      final onlyA = [...common, 'test/a_test.dart'];
      final second = await fixture.runLocal(onlyA);
      expect(second.exitCode, 1, reason: '${second.stdout}${second.stderr}');
      expect(second.stdout, contains('✗ 1 failed'));

      // Let the orphan finish writing its old passing kernel and exit.
      release.createSync();
      waited
        ..reset()
        ..start();
      while (isProcessRunning(orphanPid)) {
        if (waited.elapsed > const Duration(seconds: 15)) {
          fail('Orphan compiler (pid $orphanPid) did not exit.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      // The next run reuses the cached kernel and must still fail.
      List<File> partials() => Directory(
        '${fixture.root}/build/hottest',
      ).listSync().whereType<File>().where((it) => it.path.contains('.partial')).toList();
      expect(partials(), hasLength(1));
      final third = await fixture.runLocal(onlyA);
      expect(third.exitCode, 1, reason: '${third.stdout}${third.stderr}');
      expect(third.stdout, contains('✗ 1 failed'));

      // A later compile deletes the orphan's leftover partial file.
      final fourth = await fixture.runLocal(['--force-compile', ...onlyA]);
      expect(fourth.exitCode, 1, reason: '${fourth.stdout}${fourth.stderr}');
      expect(partials(), isEmpty);
    },
  );
}

String _passing(String name) =>
    '''
import 'package:test/test.dart';
void main() {
  test('$name passes', () {});
}
''';

String _failing(String name) =>
    '''
import 'package:test/test.dart';
void main() {
  test('$name passes', () {});
  test('$name fails', () {
    throw '$name is broken';
  });
}
''';

String _logIn(String output) => RegExp(r'build/hottest/failures/\S+__\w_fails_\w+\.log').firstMatch(output)![0]!;

Directory _wrappedDartSdk(Directory temp, {required File hold, required File started, required File release}) {
  final realSdk = dartSdkOfHottest();
  final sdk = Directory('${temp.path}/sdk')..createSync();
  Directory('${sdk.path}/bin').createSync();
  File('$realSdk/version').copySync('${sdk.path}/version');
  Link('${sdk.path}/lib').createSync('$realSdk/lib');
  Link('${sdk.path}/bin/dart').createSync('$realSdk/bin/dart');
  Link('${sdk.path}/bin/snapshots').createSync('$realSdk/bin/snapshots');

  final wrapperDart = File('${sdk.path}/wrapper.dart')
    ..writeAsStringSync('''
import 'dart:convert';
import 'dart:io';

Future<void> main(List<String> args) async {
  final realAot = ${jsonEncode('$realSdk/bin/dartaotruntime')};
  final hold = File(${jsonEncode(hold.path)});
  final started = File(${jsonEncode(started.path)});
  final release = File(${jsonEncode(release.path)});
  final outputIndex = args.indexOf('--output-dill');
  if (outputIndex == -1 || outputIndex + 1 >= args.length || !hold.existsSync()) {
    final passthrough = await Process.start(realAot, args, mode: ProcessStartMode.inheritStdio);
    exit(await passthrough.exitCode);
  }
  try {
    hold.deleteSync();
  } on FileSystemException {
    final passthrough = await Process.start(realAot, args, mode: ProcessStartMode.inheritStdio);
    exit(await passthrough.exitCode);
  }
  final target = args[outputIndex + 1];
  final staged = ${jsonEncode('${hold.parent.path}/staged.dill')};
  final forwarded = [...args]..[outputIndex + 1] = staged;
  final compiler = await Process.start(realAot, forwarded);
  final stdinSub = stdin.listen(compiler.stdin.add, onDone: () {});
  compiler.stderr.listen((_) {});
  String? boundary;
  await for (final line in compiler.stdout.transform(utf8.decoder).transform(const LineSplitter())) {
    if (boundary == null && line.startsWith('result ')) {
      boundary = line.substring('result '.length);
    } else if (boundary != null && line.startsWith('\$boundary ')) {
      break;
    }
  }
  await stdinSub.cancel();
  compiler.stdin.writeln('quit');
  await compiler.exitCode;
  File('\${started.path}.tmp')
    ..writeAsStringSync('\$pid')
    ..renameSync(started.path);
  final waited = Stopwatch()..start();
  while (!release.existsSync() && waited.elapsed < const Duration(seconds: 30)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  final stagedFile = File(staged);
  File(target).writeAsBytesSync(stagedFile.readAsBytesSync());
  stagedFile.deleteSync();
}
''');

  String quote(String path) => "'${path.replaceAll("'", "'\\''")}'";
  final aot = File('${sdk.path}/bin/dartaotruntime')
    ..writeAsStringSync('''
#!/bin/sh
if [ -f ${quote(hold.path)} ]; then
  exec ${quote(Platform.resolvedExecutable)} ${quote(wrapperDart.path)} "\$@"
fi
exec ${quote('$realSdk/bin/dartaotruntime')} "\$@"
''');
  Process.runSync('chmod', ['+x', aot.path]);
  return sdk;
}
