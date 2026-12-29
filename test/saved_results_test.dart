import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/reads.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/import_graph.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/saved_results.dart';
import 'package:test/test.dart';

void main() {
  test('an unattributed compiler input counts for every file', () {
    final graph = ImportGraph(entry: 'entry', configs: {'a': 'config', 'b': null})
      ..add('entry', (path: 'entry', files: {'entry'}, dependencies: {'a', 'config', 'b', 'worker'}))
      ..add('a', (path: 'a', files: {'a'}, dependencies: {'dep'}))
      ..add('b', (path: 'b', files: {'b'}, dependencies: <String>{}))
      ..add('dep', (path: 'dep', files: {'dep', 'part'}, dependencies: <String>{}));
    expect(graph.inputs({'a', 'b', 'config', 'dep', 'part', 'empty', 'worker'}), {
      'a': {'a', 'config', 'dep', 'part', 'empty', 'worker'},
      'b': {'b', 'empty', 'worker'},
    });
  });

  test('only hosted packages are pinned in a pub cache inside the project', () {
    String path(String relative) => Directory.current.uri.resolve(relative).toFilePath();
    final isPinned = pinnedPaths(Sdk.dart('sdk'), pubCache: path('cache'));
    expect(isPinned(path('cache/hosted/pub.dev/pkg-1.0.0/lib/a.dart')), isTrue);
    expect(isPinned(path('cache/local/lib/a.dart')), isFalse);
    expect(isPinned(path('hosted/pub.dev/pkg-1.0.0/lib/a.dart')), isFalse);
  });

  test('a project inside the pub cache or Flutter SDK is still editable', () {
    String path(String relative) => Directory.current.uri.resolve(relative).toFilePath();
    final sdk = Sdk.flutter(path('flutter'));
    for (final project in ['cache/hosted/pub.dev/pkg-1.0.0', 'flutter/packages/flutter']) {
      final isPinned = pinnedPaths(sdk, project: path(project), pubCache: path('cache'));
      expect(isPinned(path('$project/lib/a.dart')), isFalse);
      expect(isPinned(path('cache/hosted/pub.dev/other-1.0.0/lib/b.dart')), isTrue);
      expect(isPinned(path('flutter/packages/other/lib/b.dart')), isTrue);
    }
  });

  test('a recent or missing source cannot be assumed compiled', () {
    final directory = Directory.systemTemp.createTempSync('hottest_compiled_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final source = File('${directory.path}/a.dart')..createSync();
    final written = source.lastModifiedSync();
    expect(changedWhileCompiling([source.path], DateTime.now().add(const Duration(minutes: 1))), isFalse);
    expect(changedWhileCompiling([source.path], written), isTrue);
    source.deleteSync();
    expect(changedWhileCompiling([source.path], written.add(const Duration(minutes: 1))), isTrue);
  });

  _test('only a complete selection counts, including duplicates and skipped tests', (run) {
    run.finish(run.begin(), results: {0: _pass});
    expect(run.check().files, isEmpty);
    run.finish(run.begin(), results: {0: _pass, 1: TestResult(0, [], null, skipped: true)});
    final match = run.check();
    expect(match.passed, 1);
    expect(match.skipped, 1);
    expect(match.matches(_tests, null), isFalse);
  });

  _test('a failed or flaky result and a failed teardown leave no pass', (run) {
    for (final result in [
      TestResult(0, ['failure'], null),
      TestResult(0, [], null, isolationDependent: true),
    ]) {
      run.finish(run.begin(), results: {0: result, 1: _pass});
      expect(run.check().files, isEmpty);
    }
    run.finish(run.begin(), uncertain: {_file});
    expect(run.check().files, isEmpty);
  });

  _test('an interrupted selection retires its previous result before it runs', (run) {
    run.finish(run.begin());
    expect(run.check().files, [_file]);
    run.begin(['--name=other']);
    expect(run.check().files, isEmpty);
  });

  _test('a late pass cannot overwrite a newer failure or plain run', (run) {
    final old = run.begin();
    run.finish(
      run.begin(),
      results: {
        0: TestResult(0, ['failure'], null),
        1: _pass,
      },
    );
    run.finish(old);
    expect(run.check().files, isEmpty);
    final next = run.begin();
    SavedResults.invalidate();
    run.finish(next);
    expect(run.check().files, isEmpty);
  });

  _test('a missing graph uses all sources including path packages', (run) {
    run.finish(run.begin());
    expect(run.check().files, [_file]);
    run.source.writeAsStringSync('changed');
    expect(run.check().files, isEmpty);
    final next = run.begin();
    run.source.deleteSync();
    run.finish(next);
    expect(run.check().files, isEmpty);
  });

  _test('without a graph a source that starts an isolate rules out reuse', (run) {
    run.source.writeAsStringSync('Isolate.spawnUri(uri, [], null);');
    run.finish(run.begin());
    expect(run.check().files, isEmpty);
  });

  _test('a read that changed during the run cannot be saved', (run) {
    final input = File('input.txt')..writeAsStringSync('before');
    final saved = run.begin();
    final reads = FileReads([])
      ..restore(ReadKind.path, input.resolveSymbolicLinksSync(), source: _file, isDeclaring: false);
    input.writeAsStringSync('after');
    run.finish(saved, reads: reads);
    expect(run.check().files, isEmpty);
  });

  _test('unknown reads or files that did not load cannot be reused', (run) {
    run.finish(run.begin(), reads: FileReads([])..addUnknown(_file));
    expect(run.check().files, isEmpty);
    run.finish(run.begin(), declarations: []);
    expect(run.check().files, isEmpty);
  });

  _test('SDK, lockfile, package config, defines, tags and isolation affect reuse', (run) {
    for (final option in ['--isolation=test', '--tags=fast', '--dart-define=FEATURE=true', '--allow-network']) {
      run.finish(run.begin());
      expect(run.check([option]).files, isEmpty);
    }
    for (final path in ['sdk/version', 'pubspec.lock', '.dart_tool/package_config.json']) {
      run.finish(run.begin());
      expect(run.check().files, [_file]);
      File(path).writeAsStringSync('different');
      expect(run.check().files, isEmpty, reason: path);
    }
  });

  _test('a partial cache is ignored', (run) {
    run.finish(run.begin());
    File('build/hottest/results.json').writeAsStringSync('{"files":');
    expect(run.check().files, isEmpty);
  });
}

const _file = 'test/a b_test.dart';
const Declaration _testEntry = (file: _file, name: '$_file same', url: null, line: null, column: null, timeoutMs: null);
const _tests = [_testEntry, _testEntry];
final _pass = TestResult(1, [], null);

void _test(String description, void Function(_Run run) body) {
  test(description, () {
    final temp = Directory.systemTemp.createTempSync('hottest_pass_');
    addTearDown(() => temp.deleteSync(recursive: true));
    IOOverrides.runWithIOOverrides(() {
      for (final path in [_file, 'sdk/version', 'pubspec.yaml', 'pubspec.lock', '.dart_tool/package_config.json']) {
        File(path)
          ..createSync(recursive: true)
          ..writeAsStringSync('initial');
      }
      body(_Run());
    }, _Project(temp));
  });
}

class _Run {
  final source = File('dep/lib/value.dart')..createSync(recursive: true);

  SavedResults _load(List<String> args) {
    final options = Options.parse(['--skip-unchanged', ...args]);
    return SavedResults(Sdk.dart('sdk'), options, PackageConfig([]), options.name);
  }

  UnchangedFiles check([List<String> args = const []]) => _load(args).begin([_file]);

  SavedResults begin([List<String> args = const []]) => _load(args)
    ..begin([_file])
    ..compiled([File(_file).path, source.path]);

  void finish(
    SavedResults saved, {
    List<Declaration> declarations = _tests,
    Map<int, TestResult>? results,
    Set<String> uncertain = const {},
    FileReads? reads,
  }) {
    saved.finish(
      declarations: declarations,
      results: results ?? {0: _pass, 1: _pass},
      uncertain: uncertain,
      reads: reads ?? FileReads([]),
      graph: null,
      reused: const UnchangedFiles(),
    );
  }
}

// Directory.current is shared with the other test isolates.
final class _Project extends IOOverrides {
  _Project(this.root);
  final Directory root;

  @override
  Directory getCurrentDirectory() => root;

  @override
  File createFile(String path) => super.createFile(root.uri.resolveUri(Uri.file(path)).toFilePath());

  @override
  Directory createDirectory(String path) => super.createDirectory(root.uri.resolveUri(Uri.file(path)).toFilePath());
}
