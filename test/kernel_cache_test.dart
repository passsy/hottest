import 'dart:io';

import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/compile/kernel_cache.dart';
import 'package:test/test.dart';

import 'src/hottest_binary.dart';

Directory tempDir() {
  final dir = Directory.systemTemp.createTempSync('hottest_kernel_cache_test');
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

void main() {
  test('a copy has the same content, and writing to it leaves the original', () {
    final dir = tempDir();
    final original = File('${dir.path}/original.dill')..writeAsStringSync('kernel');

    cloneOrCopy(original, '${dir.path}/copy.dill');
    final copy = File('${dir.path}/copy.dill');
    expect(copy.readAsStringSync(), 'kernel');

    copy.writeAsStringSync('changed', mode: FileMode.append);
    expect(copy.readAsStringSync(), 'kernelchanged');
    expect(original.readAsStringSync(), 'kernel');
  });

  test('a destination that exists is overwritten, which clonefile refuses', () {
    final dir = tempDir();
    final original = File('${dir.path}/original.dill')..writeAsStringSync('kernel');
    final copy = File('${dir.path}/copy.dill')..writeAsStringSync('stale');

    cloneOrCopy(original, copy.path);

    expect(copy.readAsStringSync(), 'kernel');
  });

  test('a kernel is only kept when it is known to have the same flags', () {
    // The directory can be gone when a watch restarts.
    final dill = File('${tempDir().path}/build/watch-2.dill');
    final sources = File('${dill.path}.sources');
    const flags = ['-DKEY=two\nlines', '-DVERSION=1'];
    const otherFlags = ['-DKEY=two\nlines', '-DVERSION=2'];
    void compile() {
      dill.writeAsStringSync('kernel');
      sources.writeAsStringSync('sources');
    }

    dropKernelOfOtherFlags(dill, otherFlags);
    fingerprintOf(dill).deleteSync();

    // Nobody knows the flags, as after an older hottest.
    compile();
    dropKernelOfOtherFlags(dill, flags);
    expect([dill.existsSync(), sources.existsSync()], [false, false]);

    // Killed right after the compile.
    compile();
    dropKernelOfOtherFlags(dill, flags);
    expect([dill.existsSync(), sources.existsSync()], [true, true]);

    // A complete fingerprint, as after a run.
    fingerprintOf(dill).writeAsStringSync(compileFingerprint(sources, flags)!);
    dropKernelOfOtherFlags(dill, flags);
    expect(dill.existsSync(), isTrue);

    dropKernelOfOtherFlags(dill, otherFlags);
    expect([dill.existsSync(), sources.existsSync()], [false, false]);
    compile();
    dropKernelOfOtherFlags(dill, flags);
    expect(dill.existsSync(), isFalse);
  });

  test('another checkout starts from the kernel of the first', () async {
    final temp = tempDir().absolute;
    final cache = Directory('${temp.path}/cache');
    final first = await _package('${temp.path}/first');
    final second = await _package('${temp.path}/second');

    await _hottest(first, cache);
    for (final name in ['entry', 'worker', 'hybrid', 'reads']) {
      final source = File('${first.path}/build/hottest/$name.dart').readAsLinesSync();
      expect(source.take(3), contains('// ignore_for_file: type=lint, unused_import'), reason: name);
    }
    expect(
      File('${first.path}/build/hottest/entry.dart').readAsStringSync(),
      contains('(Future<void> Function() main) async => main()'),
    );

    expect(await _hottest(second, cache), contains('compile (from ~/.cache)'));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a checkout with other dependencies gets the timings, not the kernel', () async {
    final temp = tempDir().absolute;
    final cache = Directory('${temp.path}/cache');
    final first = await _package('${temp.path}/first', tests: ['a', 'b', 'c']);
    final second = await _package('${temp.path}/second', tests: ['a', 'b', 'c'], dependencies: ['path']);

    await _hottest(first, cache);
    // Run only a_test.dart so c_test.dart can only come from the restored cache.
    final output = await _hottest(second, cache, ['test/a_test.dart']);

    expect(output, isNot(contains('compile (from ~/.cache)')));
    expect(File('${second.path}/build/hottest/timings.json').readAsStringSync(), contains('c_test.dart'));
  }, timeout: const Timeout(Duration(minutes: 3)));
}

/// Runs hottest in [project], with its cache in [cache].
Future<String> _hottest(Directory project, Directory cache, [List<String> arguments = const []]) async {
  final result = await Process.run(
    Platform.resolvedExecutable,
    [...await HottestBinary.command, '--live=log', ...arguments],
    workingDirectory: project.path,
    environment: {...HottestBinary.environment, 'XDG_CACHE_HOME': cache.path},
  );
  final output = '${result.stdout}${result.stderr}';
  expect(result.exitCode, 0, reason: output);
  return output;
}

/// A package with a test file for each of [tests], at [path].
Future<Directory> _package(
  String path, {
  List<String> tests = const ['a', 'b'],
  List<String> dependencies = const [],
}) async {
  final package = Directory(path)..createSync(recursive: true);
  File('${package.path}/pubspec.yaml').writeAsStringSync(
    'name: shared\nenvironment:\n  sdk: ^3.12.0\n'
    'dependencies:\n${dependencies.map((it) => '  $it: any\n').join()}'
    'dev_dependencies:\n  test: any\n',
  );
  File('${package.path}/lib/shared.dart')
    ..createSync(recursive: true)
    ..writeAsStringSync('int answer() => 42;\n');
  for (final name in tests) {
    File('${package.path}/test/${name}_test.dart')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        "import 'package:shared/shared.dart';\nimport 'package:test/test.dart';\n\n"
        "void main() => test('$name', () => expect(answer(), 42));\n",
      );
  }
  final pubGet = await Process.run(Platform.resolvedExecutable, [
    'pub',
    'get',
    '--offline',
  ], workingDirectory: package.path);
  expect(pubGet.exitCode, 0, reason: '${pubGet.stdout}${pubGet.stderr}');
  return package;
}
