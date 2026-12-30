import 'dart:convert';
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

import 'src/project.dart';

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
    PlainRun.begin([_file]);
    run.finish(next);
    expect(run.check().files, isEmpty);
  });

  _test('a plain run without saved results creates nothing', (run) {
    expect(PlainRun.begin([_file]), isNull);
    expect(Directory('build/hottest').existsSync(), isFalse);
  });

  _test('a passing plain run keeps the complete pass even after a partial selection', (run) {
    run.finish(run.begin());
    for (final selected in [
      [0, 1],
      [1],
    ]) {
      PlainRun.begin(
        [_file],
      )!.finish(declarations: _tests, selected: selected, results: {for (final i in selected) i: _pass}, uncertain: {});
      expect(run.check().passed, 2);
    }
  });

  _test('a run of the same file under another name removes its pass', (run) {
    Link(Directory('linked').path).createSync('test');
    const linked = 'linked/a b_test.dart';
    run.saveBoth();
    PlainRun.begin([linked]);
    expect(run.checkBoth(), [_other]);
    run.saveBoth();
    run.beginOther(linked);
    expect(run.checkBoth(), [_other]);
  }, testOn: '!windows');

  _test('a run of the same file in another case removes its pass', (run) {
    final path = _file.replaceFirst('a b', 'A B');
    run.saveBoth();
    PlainRun.begin([path]);
    // Only then it is the same file.
    expect(run.checkBoth(), [if (!File(path).existsSync()) _file, _other]);
  });

  _test('a plain pass preserves the old inputs and saves no new file', (run) {
    run.finish(run.begin());
    run.source.writeAsStringSync('changed');
    PlainRun.begin(_files)!.finish(declarations: _both, selected: [0, 1], results: {0: _pass, 1: _pass}, uncertain: {});
    expect(run.checkBoth(), isEmpty);
  });

  _test('a plain failure, flaky retry or missing result removes only its file', (run) {
    for (final result in [
      TestResult(0, ['failure'], null),
      TestResult(0, [], null, isolationDependent: true),
      null,
    ]) {
      run.saveBoth();
      PlainRun.begin(_files)!.finish(
        declarations: _both,
        selected: [0, 1],
        results: {if (result != null) 0: result, 1: _pass},
        uncertain: {},
      );
      expect(run.checkBoth(), [_other]);
    }
  });

  _test('a failed or crashed tearDownAll in a plain run removes only its file', (run) {
    run.saveBoth();
    PlainRun.begin(
      _files,
    )!.finish(declarations: _both, selected: [0, 1], results: {0: _pass, 1: _pass}, uncertain: {_file});
    expect(run.checkBoth(), [_other]);
  });

  _test('a file that fails to load in a plain run loses its pass without declaring tests', (run) {
    run.saveBoth();
    PlainRun.begin(_files)!.finish(declarations: [_otherEntry], selected: [0], results: {0: _pass}, uncertain: {_file});
    expect(run.checkBoth(), [_other]);
  });

  _test('an interrupted plain run keeps passes outside the selection', (run) {
    run.saveBoth();
    PlainRun.begin([_file]);
    expect(run.checkBoth(), [_other]);
  });

  _test('a late plain pass cannot undo a newer invalidation', (run) {
    run.saveBoth();
    final old = PlainRun.begin([_file])!;
    PlainRun.begin([_file]);
    old.finish(declarations: [_testEntry], selected: [0], results: {0: _pass}, uncertain: {});
    expect(run.checkBoth(), [_other]);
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

  _test('a Flutter test config invalidates a pass when added, edited or removed', (run) {
    final config = File(_config);
    run.finish(run.begin());
    expect(run.check().files, [_file]);
    config
      ..writeAsStringSync('initial')
      ..setLastModifiedSync(DateTime(2010));
    expect(run.check().files, isEmpty);
    run.finish(run.begin());
    expect(run.check().files, [_file]);
    config.writeAsStringSync('edited');
    expect(run.check().files, isEmpty);
    run.finish(run.begin());
    expect(run.check().files, [_file]);
    config.deleteSync();
    expect(run.check().files, isEmpty);
  }, flutter: true);

  _test('a Flutter test config added during a run prevents saving the pass', (run) {
    final saved = run.begin();
    final config = File(_config)..createSync();
    run.finish(saved);
    config.deleteSync();
    expect(run.check().files, isEmpty);
  }, flutter: true);

  _test('a Flutter test config edited during a run prevents saving the pass', (run) {
    final config = File(_config)
      ..writeAsStringSync('initial')
      ..setLastModifiedSync(DateTime(2010));
    final saved = run.begin();
    config.writeAsStringSync('edited');
    run.finish(saved);
    config
      ..writeAsStringSync('initial')
      ..setLastModifiedSync(DateTime(2010));
    expect(run.check().files, isEmpty);
  }, flutter: true);

  _test('a missing asset fingerprint prevents saving and reusing a pass', (run) {
    run.finish(run.begin());
    expect(run.check().files, [_file]);
    final fingerprint = File(_fingerprint)..deleteSync();
    expect(run.check().files, isEmpty);
    run.finish(run.begin());
    expect(run.check().files, isEmpty);
    fingerprint.writeAsStringSync('initial');
    final saved = run.begin();
    fingerprint.deleteSync();
    run.finish(saved);
    fingerprint.writeAsStringSync('initial');
    expect(run.check().files, isEmpty);
  }, flutter: true);

  _test('a changed asset fingerprint prevents saving and reusing a pass', (run) {
    run.finish(run.begin());
    expect(run.check().files, [_file]);
    final fingerprint = File(_fingerprint)..writeAsStringSync('second');
    expect(run.check().files, isEmpty);
    final saved = run.begin();
    fingerprint.writeAsStringSync('third');
    run.finish(saved);
    fingerprint.writeAsStringSync('second');
    expect(run.check().files, isEmpty);
  }, flutter: true);

  _test('passes with different stamps of a shared source stay apart', (run) {
    String stamp(DateTime modified) {
      run.source.setLastModifiedSync(modified);
      return fileStamp(run.source);
    }

    void save(String file, Declaration entry) {
      final saved = run._load([])
        ..begin([file])
        ..compiled([File(file).path, run.source.path]);
      run.finish(saved, declarations: [entry], results: {0: _pass});
    }

    final (before, after) = (DateTime(2010), DateTime(2011));
    final old = stamp(before);
    save(_file, _testEntry);
    final current = stamp(after);
    save(_other, _otherEntry);
    final data = jsonDecode(File('build/hottest/results.json').readAsStringSync()) as Map;
    final stamps = [
      for (final [path, stamp] in (data['sources'] as List).cast<List>())
        if (path == run.source.path) stamp,
    ];
    expect(stamps, unorderedEquals([old, current]));

    // Take both passes out and put them back, without mixing up the stamps.
    PlainRun.begin(_files)!.finish(declarations: _both, selected: [0, 1], results: {0: _pass, 1: _pass}, uncertain: {});
    final passes = File('build/hottest/results.json').readAsStringSync();
    expect(run.checkBoth(), [_other]);
    File('build/hottest/results.json').writeAsStringSync(passes);
    stamp(before);
    expect(run.checkBoth(), [_file]);
  });

  _test('a source that files share is stored once', (run) {
    final saved = run._load([])
      ..begin(_files)
      ..compiled([for (final file in _files) File(file).path, run.source.path]);
    run.finish(saved, declarations: _both);
    final stored = File('build/hottest/results.json').readAsStringSync();
    expect(jsonEncode(run.source.path).allMatches(stored), hasLength(1));
    expect(run.checkBoth(), _files);
  });

  _test('results that refer to a missing source are ignored', (run) {
    run.saveBoth();
    final file = File('build/hottest/results.json');
    final data = jsonDecode(file.readAsStringSync()) as Map;
    file.writeAsStringSync(jsonEncode({...data, 'sources': (data['sources'] as List).take(1).toList()}));
    expect(run.checkBoth(), isEmpty);
  });

  _test('a partial cache is ignored', (run) {
    run.finish(run.begin());
    File('build/hottest/results.json').writeAsStringSync('{"files":');
    expect(run.check().files, isEmpty);
  });

  _test('finishing a run leaves a broken cache untouched', (run) {
    final file = File('build/hottest/results.json');
    for (final broken in ['{"files":', '[]']) {
      run.finish(run.begin());
      final plain = PlainRun.begin([_file])!;
      file.writeAsStringSync(broken);
      plain.finish(declarations: _tests, selected: [0, 1], results: {0: _pass, 1: _pass}, uncertain: {});
      expect(file.readAsStringSync(), broken);

      final saved = run.begin();
      file.writeAsStringSync(broken);
      run.finish(saved);
      expect(file.readAsStringSync(), broken);
    }
  });
}

const _config = 'test/flutter_test_config.dart';
const _fingerprint = 'build/hottest/assets.fingerprint';
const _file = 'test/a b_test.dart';
const Declaration _testEntry = (file: _file, name: '$_file same', url: null, line: null, column: null, timeoutMs: null);
const _tests = [_testEntry, _testEntry];
const _other = 'test/other_test.dart';
const _files = [_file, _other];
const Declaration _otherEntry = (
  file: _other,
  name: '$_other ok',
  url: null,
  line: null,
  column: null,
  timeoutMs: null,
);
const _both = [_testEntry, _otherEntry];
final _pass = TestResult(1, [], null);

void _test(String description, void Function(_Run run) body, {bool flutter = false, String? testOn}) {
  test(description, () {
    final temp = Directory.systemTemp.createTempSync('hottest_pass_');
    addTearDown(() => temp.deleteSync(recursive: true));
    IOOverrides.runWithIOOverrides(() {
      final sdk = flutter ? FakeFlutter('sdk') : Sdk.dart('sdk');
      for (final path in [
        ..._files,
        '${sdk.dartSdk}/version',
        'pubspec.yaml',
        'pubspec.lock',
        '.dart_tool/package_config.json',
        if (flutter) _fingerprint,
      ]) {
        File(path)
          ..createSync(recursive: true)
          ..writeAsStringSync('initial');
      }
      body(_Run(sdk));
    }, Project(temp));
  }, testOn: testOn);
}

class _Run {
  _Run(this.sdk);

  final Sdk sdk;
  final source = File('dep/lib/value.dart')..createSync(recursive: true);

  SavedResults _load(List<String> args) {
    final options = Options.parse(['--skip-unchanged', ...args]);
    return SavedResults(sdk, options, PackageConfig([]), options.name);
  }

  UnchangedFiles check([List<String> args = const []]) => _load(args).begin([_file]);

  void beginOther(String file) => _load([]).begin([file]);

  void saveBoth() {
    final saved = _load([])
      ..begin(_files)
      ..compiled([for (final file in _files) File(file).path]);
    finish(saved, declarations: _both);
  }

  Iterable<String> checkBoth() => _load([]).begin(_files).files;

  SavedResults begin([List<String> args = const []]) => _load(args)
    ..begin([_file])
    ..compiled([File(_file).path, source.path, if (File(_config).existsSync()) File(_config).path]);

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
