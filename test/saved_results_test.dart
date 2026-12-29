import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/reads.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/saved_results.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:hottest/src/test_report.dart';
import 'package:test/test.dart';

void main() {
  test('a started program imports a path dependency outside the project', () {
    final project = _project(_startsProgram);
    project.write('bin/tool.dart', "import 'package:dep/value.dart';");
    project.write('../dep/lib/value.dart', 'const value = 1;');
    project.record(project.load(), {0: _pass});
    expect(project.check().files, contains(_file));
    project.write('../dep/lib/value.dart', 'const value = 2;');
    expect(project.check().files, isEmpty);
  });

  test('a started program covers bin/ of unpinned path dependencies and their imports', () {
    final _Project project = _project("void run() => Process.run('dart', ['run', 'dep:tool']);");
    project
      ..write('../dep/bin/tool.dart', "import 'package:dep/helper.dart';\nvoid main() => print(value);")
      ..write('../dep/lib/helper.dart', 'const value = 1;')
      ..record(project.load(), {0: _pass});
    expect(project.check().files, [_file]);

    // Editing the executable in the path dependency invalidates the result.
    project.write('../dep/bin/tool.dart', "import 'package:dep/helper.dart';\nvoid main() => print(value + 1);");
    expect(project.check().files, isEmpty);
    project.record(project.load(), {0: _pass});
    expect(project.check().files, [_file]);

    // Editing a library imported only by that executable also invalidates.
    project.write('../dep/lib/helper.dart', 'const value = 2;');
    expect(project.check().files, isEmpty);

    // Adding a new file to the dependency's bin/ during the run prevents saving.
    final SavedResults run = project.load();
    project.write('../dep/bin/extra.dart', 'void main() {}');
    project.record(run, {0: _pass});
    project.file('../dep/bin/extra.dart').deleteSync();
    expect(project.check().files, isEmpty);
  });

  test('a started program counts an unreadable path dependency bin/ as unknown, ordinary tests do not scan it', () {
    final _Project programProject = _project(_startsProgram);
    final Directory bin = programProject.directory('../dep/bin')..createSync(recursive: true);
    addTearDown(() => Process.runSync('chmod', ['755', bin.path]));
    Process.runSync('chmod', ['000', bin.path]);
    programProject.record(programProject.load(), {0: _pass});
    expect(programProject.check().files, isEmpty);

    // A test that starts no program does not scan dependency bin/ directories.
    final _Project plainProject = _project();
    final Directory plainBin = plainProject.directory('../dep/bin')..createSync(recursive: true);
    addTearDown(() => Process.runSync('chmod', ['755', plainBin.path]));
    Process.runSync('chmod', ['000', plainBin.path]);
    plainProject.record(plainProject.load(), {0: _pass});
    expect(plainProject.check().files, [_file]);
  }, testOn: '!windows');

  test('a started program ignores bin/ of pinned packages', () {
    final _Project project = _project(_startsProgram);
    project.write('../pinned/bin/tool.dart', 'void main() {}');
    final PackageConfig packages = PackageConfig([
      (name: 'pinned', root: project.path('../pinned'), lib: withSeparator(project.path('../pinned/lib'))),
      (name: 'app', root: project.root.path, lib: withSeparator(project.path('lib'))),
    ]);
    SavedResults load() {
      final SourceHashes sources = SourceHashes(packages, (String it) => it.contains('pinned'), project: project.root);
      final SavedResults saved = SavedResults(
        project.results,
        'key',
        'packages',
        sources: sources,
        roots: [project.root.path],
        configs: const {_file: null},
      )..refresh([project.file(_file).absolute.path]);
      saved.sources.settle();
      return saved;
    }

    project.record(load(), {0: _pass});
    expect(load().check([_file], null).files, [_file]);
    project.write('../pinned/bin/tool.dart', 'void main() => print(1);');
    expect(load().check([_file], null).files, [_file]);
  });

  test('a started program needs a source in lib/build', () {
    final project = _project('''
import 'process.dart';
void main() => TestProcess.start('dart', ['bin/tool.dart']);
''');
    project
      // Like the one of package:test_process.
      ..write('process.dart', '''
class TestProcess {
  static Future<Process> start(String executable, List<String> args) => Process.start(executable, args);
}
''')
      ..write('bin/tool.dart', "import '../lib/build/it.dart';")
      ..write('lib/build/it.dart', 'const it = 1;')
      ..record(project.load(), {0: _pass});
    expect(project.check().files, contains(_file));
    project.write('lib/build/it.dart', 'const it = 2;');
    expect(project.check().files, isEmpty);
  });

  test('a started program can need what is in an unreadable directory', () {
    final project = _project(_startsProgram);
    final data = project.directory('data')..createSync();
    addTearDown(() => Process.runSync('chmod', ['755', data.path]));
    project.write('bin/tool.dart', 'void main() {}');
    Process.runSync('chmod', ['000', data.path]);
    project.record(project.load(), {0: _pass});
    expect(project.check().files, isEmpty);
  }, testOn: '!windows');

  test('a started program can need a hidden directory, but not what tools write', () {
    final project = _project(_startsProgram);
    project
      ..write('.github/scripts/check.dart', '1')
      ..record(project.load(), {0: _pass});
    for (final path in ['.dart_tool/it.dart', '.git/it.dart', '.idea/it.dart']) {
      project.write(path, '1');
    }
    expect(project.check().files, [_file]);
    project.write('.github/scripts/check.dart', '2');
    expect(project.check().files, isEmpty);
  });

  test('a started program can need what a symlink in the project leads to', () {
    final project = _project(_startsProgram);
    project
      ..write('../dep/tool/a.dart', '1')
      ..write('../dep/tool/b.dart', '2')
      ..write('bin/it.dart', '1');
    Link(project.path('bin/above')).createSync('..');
    final file = Link(project.path('bin/link.dart'))..createSync('../../dep/tool/a.dart');
    project.record(project.load(), {0: _pass});
    expect(project.check().files, [_file]);
    project.write('../dep/tool/b.dart', '3');
    expect(project.check().files, [_file]);
    file.updateSync('../../dep/tool/b.dart');
    expect(project.check().files, isEmpty);

    final directory = Link(project.path('tool'))..createSync('../dep/tool');
    project.record(project.load(), {0: _pass});
    expect(project.check().files, [_file]);
    project.write('../dep/tool/a.dart', '2');
    expect(project.check().files, isEmpty);
    project
      ..record(project.load(), {0: _pass})
      ..directory('../dep/other').createSync();
    directory.updateSync('../dep/other');
    expect(project.check().files, isEmpty);
  }, testOn: '!windows');

  test('a started program has no result with a symlink out of the project, but for packages that never change', () {
    final project = _project(_startsProgram);
    project
      ..write('../pinned/lib/it.dart', '1')
      ..write('../sdk/bin/flutter', '')
      ..write('../outside/it.dart', '1');
    project.directory('ios/.symlinks/plugins').createSync(recursive: true);
    project.directory('.fvm').createSync();
    Link(project.path('ios/.symlinks/plugins/it')).createSync('../../../../pinned');
    Link(project.path('.fvm/flutter_sdk')).createSync('../../sdk');
    project.record(project.load(), {0: _pass});
    expect(project.check().files, [_file]);
    final link = Link(project.path('bin'))..createSync('../outside');
    project.record(project.load(), {0: _pass});
    expect(project.check().files, isEmpty);
    link.updateSync('../outside/it.dart');
    // No source, nothing starts it.
    project.record(project.load(), {0: _pass});
    expect(project.check().files, [_file]);
    link.renameSync(project.path('bin.dart'));
    project.record(project.load(), {0: _pass});
    expect(project.check().files, isEmpty);
  }, testOn: '!windows');

  test('a started program skips real Flutter and Dart SDK directories inside the project', () {
    final _Project project = _project(_startsProgram);
    project
      ..write('.flutter/bin/flutter', '')
      ..write('.flutter/packages/flutter/lib/material.dart', '1')
      ..write('dart-sdk/version', '3.12.0')
      ..write('dart-sdk/bin/snapshots/frontend_server_aot.dart.snapshot', '')
      ..write('dart-sdk/lib/core/core.dart', '1')
      ..record(project.load(), {0: _pass});
    expect(project.check().files, [_file]);
    project
      ..write('.flutter/packages/flutter/lib/material.dart', '2')
      ..write('dart-sdk/lib/core/core.dart', '2');
    expect(project.check().files, [_file]);
  });

  test(
    'a started program ignores linked git worktrees unless they hold a root, but keeps vendored repos and imports',
    () {
      final _Project project = _project(_startsProgram);
      project
        ..write('.claude/worktrees/w1/.git', 'gitdir: /repo/.git/worktrees/w1\n')
        ..write('.claude/worktrees/w1/lib/other.dart', '1')
        ..write('.claude/worktrees/dep-wt/.git', 'gitdir: /repo/.git/worktrees/dep-wt\n')
        ..write('.claude/worktrees/dep-wt/pkg/lib/dep.dart', '1')
        ..write('vendor/repo/.git/HEAD', 'ref: refs/heads/main\n')
        ..write('vendor/repo/lib/v.dart', '1')
        ..write('sub/.git', 'gitdir: ../.git/modules/sub\n')
        ..write('sub/lib/s.dart', '1');
      final PackageConfig packages = PackageConfig([
        (
          name: 'dep',
          root: project.path('.claude/worktrees/dep-wt/pkg'),
          lib: withSeparator(project.path('.claude/worktrees/dep-wt/pkg/lib')),
        ),
        (name: 'app', root: project.root.path, lib: project.path('lib/')),
      ]);
      SavedResults load() {
        final SourceHashes sources = SourceHashes(packages, (_) => false, project: project.root);
        final SavedResults saved = SavedResults(
          project.results,
          'key',
          'packages',
          sources: sources,
          roots: [project.root.path],
          configs: const {_file: null},
        )..refresh([project.file(_file).absolute.path]);
        saved.sources.settle();
        return saved;
      }

      project.record(load(), {0: _pass});
      expect(load().check([_file], null).files, [_file]);

      // Unrelated linked worktree does not invalidate.
      project.write('.claude/worktrees/w1/lib/other.dart', '2');
      expect(load().check([_file], null).files, [_file]);

      // Path dependency inside a linked worktree invalidates.
      project.write('.claude/worktrees/dep-wt/pkg/lib/dep.dart', '2');
      expect(load().check([_file], null).files, isEmpty);
      project.record(load(), {0: _pass});

      // Vendored repo (.git directory) invalidates.
      project.write('vendor/repo/lib/v.dart', '2');
      expect(load().check([_file], null).files, isEmpty);
      project.record(load(), {0: _pass});

      // Git submodule (.git file pointing to modules/) invalidates.
      project.write('sub/lib/s.dart', '2');
      expect(load().check([_file], null).files, isEmpty);
      project.record(load(), {0: _pass});

      // Explicit import into a linked worktree is still followed.
      project
        ..write(_file, "import '.claude/worktrees/w1/lib/other.dart';\n$_startsProgram")
        ..record(load(), {0: _pass});
      expect(load().check([_file], null).files, [_file]);
      project.write('.claude/worktrees/w1/lib/other.dart', '3');
      expect(load().check([_file], null).files, isEmpty);
    },
  );

  test('a project that is itself a linked git worktree still scans its own sources', () {
    final _Project project = _project(_startsProgram);
    project
      ..write('.git', 'gitdir: /repo/.git/worktrees/current\n')
      ..write('bin/tool.dart', '1')
      ..write('.claude/worktrees/other/.git', 'gitdir: /repo/.git/worktrees/other\n')
      ..write('.claude/worktrees/other/bin/tool.dart', '1')
      ..record(project.load(), {0: _pass});
    expect(project.check().files, [_file]);
    project.write('.claude/worktrees/other/bin/tool.dart', '2');
    expect(project.check().files, [_file]);
    project.write('bin/tool.dart', '2');
    expect(project.check().files, isEmpty);
  });

  test('only a package in the pub cache or active Flutter SDK never changes', () {
    final _Project project = _project();
    void expectPinned(bool Function(String path) isPinned, Map<String, bool> paths) {
      for (final MapEntry(key: path, value: isExpected) in paths.entries) {
        expect(isPinned(project.path(path)), isExpected, reason: path);
      }
    }

    final String root = project.root.path;
    final Sdk dartSdk = Sdk.dart(dartSdkOfHottest());
    expectPinned(pinnedPaths(dartSdk, project: root, pubCache: project.path('.pub-cache')), {
      '../hosted/pub.dev/it-1.2.0/lib/it.dart': true,
      'lib/hosted/pub.dev/it-1.2.0/it.dart': false,
      '../dep/lib/hosted/pub.dev/it.dart': false,
      '.pub-cache/hosted/pub.dev/path-1.9.0/lib/path.dart': true,
      '.pub-cache/git/path/lib/path.dart': false,
    });
    expectPinned(pinnedPaths(Sdk.flutter(project.path('.flutter')), project: root), {
      '.flutter/packages/flutter/lib/material.dart': true,
      'lib/app.dart': false,
    });
    // The tests of a package of the SDK.
    expectPinned(pinnedPaths(Sdk.flutter(root), project: project.path('packages/flutter')), {
      'packages/flutter/lib/material.dart': false,
      'packages/flutter_test/lib/flutter_test.dart': true,
    });
  });

  test('a linked Flutter SDK or pub cache never changes, whichever path names it', () {
    final _Project project = _project();
    final String package = project.path('../sdk/packages/flutter');
    for (final String path in ['.fvm', '../sdk/packages/flutter/.fvm', '../cache']) {
      project.directory(path).createSync(recursive: true);
    }
    Link(project.path('.fvm/flutter_sdk')).createSync('../../sdk');
    Link(project.path('.pub-cache')).createSync('../cache');
    Link('$package/.fvm/flutter_sdk').createSync(project.path('../sdk'));
    final bool Function(String path) isPinned = pinnedPaths(
      Sdk.flutter(project.path('.fvm/flutter_sdk')),
      project: project.root.path,
      pubCache: project.path('.pub-cache'),
    );
    for (final String path in [
      '.fvm/flutter_sdk/packages/flutter/lib/it.dart',
      '../sdk/packages/flutter/lib/it.dart',
      '.pub-cache/hosted/pub.dev/it-1.2.0/lib/it.dart',
      '../cache/hosted/pub.dev/it-1.2.0/lib/it.dart',
    ]) {
      expect(isPinned(project.path(path)), isTrue, reason: path);
    }
    // The project can be in the SDK that it links to.
    final bool Function(String path) isPinnedInSdk = pinnedPaths(
      Sdk.flutter('$package/.fvm/flutter_sdk'),
      project: package,
    );
    expect(isPinnedInSdk('$package/lib/it.dart'), isFalse);
    expect(isPinnedInSdk(project.path('../sdk/packages/flutter_test/lib/it.dart')), isTrue);
  }, testOn: '!windows');

  test('a changed project-local Flutter SDK version invalidates saved results', () {
    final _Project project = _project("import 'package:flutter/material.dart';");
    project
      ..write('.flutter/bin/flutter', '')
      ..write('.flutter/version', '3.29.0')
      ..write('.flutter/bin/cache/flutter.version.json', '{"frameworkVersion":"3.29.0"}')
      ..write('.flutter/bin/cache/dart-sdk/bin/dart${Platform.isWindows ? '.exe' : ''}', 'dart')
      ..write('.flutter/packages/flutter/lib/material.dart', 'const v = 1;');
    final Sdk sdk = Sdk.flutter(project.path('.flutter'));
    final PackageConfig packages = PackageConfig([
      (
        name: 'flutter',
        root: project.path('.flutter/packages/flutter'),
        lib: withSeparator(project.path('.flutter/packages/flutter/lib')),
      ),
      (name: 'app', root: project.root.path, lib: project.path('lib/')),
    ]);
    SavedResults load() {
      final SourceHashes sources = SourceHashes(
        packages,
        pinnedPaths(sdk, project: project.root.path),
        project: project.root,
      );
      final SavedResults saved = SavedResults(
        project.results,
        sdkKey(sdk).join('|'),
        'packages',
        sources: sources,
        roots: [project.root.path],
        configs: const {_file: null},
      )..refresh([project.file(_file).absolute.path]);
      saved.sources.settle();
      return saved;
    }

    project.record(load(), {0: _pass});
    expect(load().check([_file], null).files, [_file]);

    // Pinned SDK source edits are ignored while the SDK version stays the same.
    project.write('.flutter/packages/flutter/lib/material.dart', 'const v = 2;');
    expect(load().check([_file], null).files, [_file]);

    // Updating the Flutter SDK version invalidates the saved result.
    project.write('.flutter/version', '3.30.0');
    expect(load().check([_file], null).files, isEmpty);
  });

  test('a started program skips hosted packages in the configured project-local pub cache', () {
    final _Project project = _project(_startsProgram);
    project
      ..write('.pub-cache/hosted/pub.dev/path-1.9.0/lib/path.dart', '1')
      ..write('other_cache/hosted/pub.dev/path-1.9.0/lib/path.dart', '1');
    final Sdk sdk = Sdk.dart(dartSdkOfHottest());
    final String cache = project.path('.pub-cache');
    SavedResults load() {
      final SourceHashes sources = SourceHashes(
        PackageConfig([]),
        pinnedPaths(sdk, project: project.root.path, pubCache: cache),
        project: project.root,
      );
      final SavedResults saved = SavedResults(
        project.results,
        'key',
        'packages',
        sources: sources,
        roots: [project.root.path],
        configs: const {_file: null},
      )..refresh([project.file(_file).absolute.path]);
      saved.sources.settle();
      return saved;
    }

    project.record(load(), {0: _pass});
    expect(load().check([_file], null).files, [_file]);
    project.write('.pub-cache/hosted/pub.dev/path-1.9.0/lib/path.dart', '2');
    expect(load().check([_file], null).files, [_file]);
    project.write('other_cache/hosted/pub.dev/path-1.9.0/lib/path.dart', '2');
    expect(load().check([_file], null).files, isEmpty);
  });

  test('namedTestsIn finds test file names with paths, dots, hyphens, and underscores', () {
    expect(namedTestsIn('no test files here'), isEmpty);
    expect(namedTestsIn("'_test.dart' and foo_test.dartx"), isEmpty);
    expect(namedTestsIn("run('test/a_test.dart', 'my-pkg.v2_test.dart', \"sub/a_test.dart\", b.1-c_test.dart)"), [
      'a_test.dart',
      'my-pkg.v2_test.dart',
      'b.1-c_test.dart',
    ]);
  });

  test('only a file that was asked for and ran a test has a result', () {
    final _Project project = _project();
    // As of another hottest, or with a space in its path.
    project.record(project.load(), {1: _pass}, names: ['$_file one', 'other_test.dart one', 'my file_test.dart one']);
    project.record(project.load(), {0: _pass}, names: ['other_test.dart one']);
    project.record(project.load(), {}, names: []);
    final json = jsonDecode(project.results.readAsStringSync()) as Map<String, dynamic>;
    expect(json['files'], isEmpty);
    expect(project.check().reasons, {RunReason.isNew: 1});
  });

  test('a changed dependency-override lib directory has a non-empty name', () {
    final String libPath = withSeparator('/tmp/pinned/lib');
    expect(baseName(withoutSlash(libPath)), 'lib');
    expect(formatChangedNames([libPath].map((String path) => baseName(withoutSlash(path)))), 'lib');
  });

  test('two tests of the same name have no result', () {
    final project = _project();
    project.record(project.load(), {0: _failure, 1: _pass}, names: ['$_file same', '$_file same']);
    expect(project.check().files, isEmpty);
  });

  test('a source edit during a failed program run invalidates the earlier pass', () {
    final project = _project(_startsProgram);
    project.write('bin/tool.dart', 'void main() {}');
    project.record(project.load(), {0: _pass});
    final run = project.load();
    project.write('bin/tool.dart', 'void main() => print(1);');
    project.record(run, {0: _failure});
    project.write('bin/tool.dart', 'void main() {}');
    expect(project.check().files, isEmpty);
  });

  for (final (source, isReusable) in [(_startsProgram, false), ('void main() {}', true)]) {
    test('a new source during the run counts for ${isReusable ? 'no ordinary test' : 'a started program'}', () {
      final project = _project(source);
      project.write('bin/tool.dart', 'void main() {}');
      final run = project.load();
      project.write('tool/new.dart', 'const it = 1;');
      project.record(run, {0: _pass});
      project.file('tool/new.dart').deleteSync();
      expect(project.check().files, isReusable ? [_file] : isEmpty);
    });
  }

  for (final call in [
    "Isolate.run(() => read('data.txt'))",
    "compute<String, String>(read, 'data.txt')",
    "File.fromRawPath(utf8.encode('data.txt')).readAsString()",
    "IOOverrides.runZoned(() async => read('data.txt'))",
  ]) {
    test('a read inside $call cannot be reused', () {
      final project = _project("import 'helper.dart';");
      project.write('helper.dart', '''
String read(String path) => File(path).readAsStringSync();
Future<String> run() => $call;
''');
      project.write('data.txt', 'ok');
      project.record(project.load(), {0: _pass});
      project.write('data.txt', 'bad');
      expect(project.check().files, isEmpty);
    });
  }

  test('an upgrade rescans the imports that the earlier scanner missed', () {
    final project = _project("import 'used.dart';");
    project.write('used.dart', 'const value = 1;');
    project.file(_file).setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 1)));
    project.record(project.load(), {0: _pass});
    final json = jsonDecode(project.results.readAsStringSync()) as Map<String, dynamic>;
    json['hottest'] = 'older';
    final scan = (json['sources'] as Map)[project.file(_file).absolute.path] as List;
    expect(scan.removeLast(), project.file('used.dart').absolute.path);
    project.results.writeAsStringSync(jsonEncode(json));
    project.record(project.load(), {0: _pass});
    project.write('used.dart', 'const value = 2;');
    expect(project.check().files, isEmpty);
  });

  test('a filtered pass survives undo', () {
    final project = _project('first');
    project.record(project.load(), {0: _pass}, names: _names);
    project.write(_file, 'second');
    project.record(project.load(), {0: _pass, 1: _pass}, names: _names);
    project.write(_file, 'first');
    expect(project.check('one').files, [_file]);
    expect(project.check().reasons, {RunReason.changed: 1});
    expect(project.check('none').files, [_file]);
    project.write(_file, 'third');
    expect(project.check('one').reasons, {RunReason.changed: 1});
  });

  test('a pass alone neither covers nor clears the failure of all tests', () {
    final project = _project();
    project.record(project.load(), {0: _pass, 1: _failure}, names: _names);
    expect(project.check('two').reasons, {RunReason.failed: 1});
    project.record(project.load(), {1: _pass}, names: _names);
    expect(project.check('two').files, [_file]);
    expect(project.check().reasons, {RunReason.failed: 1});
    project.record(project.load(), {0: _pass, 1: _pass}, names: _names);
    expect(project.check().files, [_file]);
  });

  test('a pass of all tests does not cover one alone, whose failure runs all again', () {
    final project = _project();
    project.record(project.load(), {0: _pass, 1: _pass}, names: _names);
    expect(project.check().files, [_file]);
    expect(project.check('two').reasons, {RunReason.isNew: 1});
    project.record(project.load(), {1: _failure}, names: _names);
    expect(project.check().reasons, {RunReason.failed: 1});
  });

  test('a skip of all tests is not reused once the skipped one failed alone', () {
    final project = _project();
    project.record(project.load(), {0: _pass, 1: TestResult(0, [], null, skipped: true)}, names: _names);
    expect(project.check().files, [_file]);
    project.record(project.load(), {1: _failure}, names: _names);
    expect(project.check().reasons, {RunReason.failed: 1});
  });

  test('passes of parts, as from stopped runs, do not add up', () {
    final project = _project();
    project.record(project.load(), {0: _pass}, names: _names);
    project.record(project.load(), {1: _pass}, names: _names);
    expect(project.check('one').files, [_file]);
    expect(project.check('two').files, [_file]);
    expect(project.check().reasons, {RunReason.isNew: 1});
  });

  test('a skipped test stays skipped in the saved results and in watch', () {
    final project = _project();
    final skipped = TestResult(0, [], null, skipped: true);
    project.record(project.load(), {0: _pass, 1: skipped}, names: _names);
    project.record(project.load(), {1: skipped}, names: _names);
    final both = project.check();
    final one = project.check('two');
    expect(one.passed, 0);
    expect(one.skipped, 1);
    expect(both.outcomes, {_names.first: TestOutcome.passed, _names.last: TestOutcome.skipped});
    expect(both.describeSkipped(), 'skipped 1 unchanged test file with 1 passed test and 1 skipped test');
    expect(overallStateText(passed: both.passed, skipped: both.skipped, flaky: 1), '  => 1 passed, 1 skipped, 1 flaky');
  });

  test('a stopped run counts only passes as passed', () {
    expect(
      stoppedText(5, TestOutcome.values),
      'stopped: 1 of 5 tests passed, 1 failed, 1 skipped, 1 flaky, 1 did not run to the end',
    );
    expect(stoppedText(2, [TestOutcome.passed, TestOutcome.failed]), 'stopped: 1 of 2 tests passed, 1 failed');
  });

  test('a flaky test runs again even after a pass', () {
    final project = _project();
    project.record(project.load(), {0: _pass});
    project.record(project.load(), {
      0: TestResult(1, ['failed'], null, isolationDependent: true),
    });
    expect(project.check().reasons, {RunReason.failed: 1});
  });

  test('describeRunning filters reasons to the requested files', () {
    final _Project project = _project();
    project
      ..write('b_test.dart', 'void main() {}')
      ..write('c_test.dart', 'void main() {}');
    final SavedResults saved = SavedResults(
      project.results,
      'key',
      'packages',
      sources: project.sources,
      roots: [project.root.path],
      configs: const {_file: null, 'b_test.dart': null, 'c_test.dart': null},
    )..refresh([project.path(_file), project.path('b_test.dart'), project.path('c_test.dart')]);
    saved.sources.settle();
    project.record(saved, {0: _failure}, names: ['$_file one']);
    final UnchangedFiles checked = saved.check([_file, 'b_test.dart', 'c_test.dart'], null);
    expect(checked.describeRunning(), 'running 3 test files: 1 failed before, 2 without a result');
    expect(checked.describeRunning(only: {_file}), 'running 1 test file: 1 failed before');
    expect(checked.describeRunning(only: {'b_test.dart'}), 'running 1 test file: 1 without a result');
  });

  test('retargeting a symlink before .. invalidates saved results', () async {
    final _Project project = _project();
    project
      ..write('a/value', '1')
      ..write('b/value', '2')
      // Where the results are, a new directory would make root too new.
      ..write('build/it', '0')
      ..directory('a/child').createSync(recursive: true)
      ..directory('b/child').createSync(recursive: true);
    final Link link = Link(project.path('dir'))..createSync('a/child');
    await project.settle();

    final ReadRecorder recorder = ReadRecorder([project.root.path]);
    IOOverrides.runWithIOOverrides(() {
      expect(File('${project.root.path}/dir/../value').readAsStringSync(), '1');
    }, recorder);
    final ({List<(ReadKind, String)> reads, bool isComplete}) taken = recorder.take();
    expect(taken.isComplete, isTrue);
    final FileReads reads = FileReads([project.root.path]);
    for (final (ReadKind kind, String path) in taken.reads) {
      reads.restore(kind, path, source: _file, isDeclaring: false);
    }

    project.record(project.load(), {0: _pass}, reads: reads);
    expect(project.check().files, [_file]);
    link.updateSync('b/child');
    expect(project.check().files, isEmpty);
  }, testOn: '!windows');

  test('a failed write removes the earlier pass', () {
    final project = _project();
    project.record(project.load(), {0: _pass});
    expect(project.results.existsSync(), isTrue);
    Directory('${project.results.path}.$pid').createSync();
    project.record(project.load(), {0: _failure});
    expect(project.results.existsSync(), isFalse);
  });

  test('a listed symlink leads to another directory', () async {
    final project = _project();
    project
      ..write('data/a/it.txt', '1')
      ..write('data/b/it.txt', '2');
    final link = Link(project.path('data/link'))..createSync('a');
    await project.settle();
    project.record(project.load(), {0: _pass}, reads: project.reads(ReadKind.tree, 'data'));
    expect(project.check().files, [_file]);
    link.updateSync('b');
    expect(project.check().files, isEmpty);
  }, testOn: '!windows');

  test('a listed directory has a symlink out of the project', () async {
    final project = _project();
    project.directory('../outside').createSync();
    project.directory('data').createSync();
    Link(project.path('data/link')).createSync(project.directory('../outside').path);
    await project.settle();
    project.record(project.load(), {0: _pass}, reads: project.reads(ReadKind.tree, 'data'));
    expect(project.check().files, isEmpty);
  }, testOn: '!windows');

  test('a listing with up to 5000 entries has a result', () {
    final _Project project = _project();
    final Directory data = project.directory('data')..createSync();
    for (int i = 0; i < 5000; i++) {
      Directory('${data.path}/$i').createSync();
    }
    final FileReads reads = project.reads(ReadKind.list, 'data');
    final SavedResults saved = project.load();
    bool hasResult() {
      final DateTime start = DateTime.now().add(fileTimeLag * 2);
      project.record(saved, {0: _pass}, reads: reads, start: start);
      return saved.hasLoaded(_file);
    }

    expect(hasResult(), isTrue);
    project.file('data/extra').createSync();
    expect(hasResult(), isFalse);
  });

  test('a listing has hidden directories, but not what tools write', () async {
    final project = _project();
    project
      ..write('configs/.well-known/info.json', '1')
      ..write('example/pubspec.yaml', '')
      // Where the results are, a new directory would be too new.
      ..write('build/it', '0');
    await project.settle();
    final tree = project.reads(ReadKind.tree, '../project');
    project.record(project.load(), {0: _pass}, reads: tree);
    for (final path in ['.dart_tool/it', '.git/it', 'build/it', 'example/.dart_tool/it', '.idea/it', '.DS_Store']) {
      project.write(path, '1');
    }
    expect(project.check().files, [_file]);
    project.write('configs/.well-known/info.json', '2');
    expect(project.check().files, isEmpty);

    await project.settle();
    project.record(project.load(), {0: _pass}, reads: project.reads(ReadKind.list, 'configs'));
    expect(project.check().files, [_file]);
    project.directory('configs/.new').createSync();
    expect(project.check().files, isEmpty);
  });

  for (final path in ['data', 'data/it.sh']) {
    test('the mode of $path counts', () async {
      final project = _project();
      project.write('data/it.sh', '1');
      void chmod(String mode) => Process.runSync('chmod', [mode, project.path(path)]);
      chmod('700');
      await project.settle();
      project.record(project.load(), {0: _pass}, reads: project.reads(ReadKind.path, path));
      expect(project.check().files, [_file]);
      chmod('755');
      expect(project.check().files, isEmpty);
      chmod('700');
      expect(project.check().files, [_file]);
    }, testOn: '!windows');
  }

  for (final (name, file, change) in [
    // From outside the project, where no read counts.
    (
      'moved another file over one it read',
      'data/a.txt',
      (_Project project) => project.file('../moved.txt').renameSync(project.path('data/a.txt')),
    ),
    (
      'made a symlink it read lead elsewhere',
      'data/link',
      (_Project project) => Link(project.path('data/link')).updateSync('b.txt'),
    ),
  ]) {
    for (final isDuringRun in [false, true]) {
      test('${isDuringRun ? 'a test' : 'after its run, something'} $name', () async {
        final project = _project();
        project
          ..write('data/a.txt', '1')
          ..write('data/b.txt', '2')
          ..write('../moved.txt', '2');
        Link(project.path('data/link')).createSync('a.txt');
        await project.settle();
        final run = project.load();
        final start = DateTime.now();
        final reads = project.reads(ReadKind.path, file);
        if (isDuringRun) {
          change(project);
          project.record(run, {0: _pass}, reads: reads, start: start);
        } else {
          project.record(run, {0: _pass}, reads: reads, start: start);
          expect(project.check().files, [_file]);
          change(project);
        }
        expect(project.check().files, isEmpty);
      }, testOn: '!windows');
    }
  }

  test('a directory inside a listing was relinked during the test', () async {
    final project = _project();
    for (final name in ['data', 'via', 'a', 'b']) {
      project.directory(name).createSync();
    }
    final link = Link(project.file('via/target').path)..createSync('../a');
    Link(project.file('data/link').path).createSync('../via/target');
    final reads = project.reads(ReadKind.list, 'data');
    final run = project.load();
    // Only the intermediate link's parent gets a new time.
    await project.settle();
    link.updateSync('../b');
    final start = project.directory('via').statSync().changed.add(fileTimeLag);
    project.record(run, {0: _pass}, reads: reads, start: start);
    expect(project.check().files, isEmpty);
  }, testOn: '!windows');

  group('the hash of a test file', () {
    for (final (name, directive) in [
      ('an import', "import 'package:app/used.dart';"),
      ('a raw string', "import r'lib/used.dart';"),
      ('a triple quote', "import '''lib/used.dart''';"),
      ('adjacent strings', "import 'stub.dart''lib/used.dart';"),
      ('a missing semicolon', "import 'lib/used.dart'"),
      ('a quote between imports', "import 'stub.dart'; // import \"\r\nimport \"lib/used.dart\";"),
      ('a semicolon in a block comment', "import 'stub.dart' /* don't; */ if (dart.library.io) 'lib/used.dart';"),
      ('an export', "export 'lib/used.dart' show used;"),
      ('a part', 'part "lib/used.dart";'),
      ('a conditional import', "import 'stub.dart'\n    if (dart.library.io) 'lib/used.dart' as it;"),
      ('one after a semicolon in a comment', "import 'stub.dart' // web; or\n if (dart.library.io) 'lib/used.dart';"),
      ('one next to text that is no path', "import '%FF.dart'; import '//host/it.dart'; import 'lib/used.dart';"),
      ('one after a comment', "/* part of what doesn't*.dart' */ import 'package:app/used.dart';"),
      ('one through another file', "import 'between.dart';"),
    ]) {
      test('covers $name', () {
        final project = _project();
        final sources = project.sources;
        project.write('a_test.dart', '$directive\nvoid main() {}');
        project.write('between.dart', "import 'lib/used.dart';");
        project.write('lib/used.dart', 'var used = 1;');
        project.write('lib/other.dart', '1');
        sources.refresh([project.path('a_test.dart')]);
        final before = sources.hashOf([project.path(_file)]);
        project.write('lib/other.dart', '2');
        sources.refresh([project.path('lib/other.dart')]);
        expect(sources.hashOf([project.path(_file)]), before);
        project.write('lib/used.dart', 'var used = 2;');
        sources.refresh([project.path('lib/used.dart')]);
        expect(sources.hashOf([project.path(_file)]), isNot(before));
        project.write('lib/used.dart', 'var used = 1;');
        sources.refresh([project.path('lib/used.dart')]);
        expect(sources.hashOf([project.path(_file)]), before);
      });
    }

    test('covers imports with the other quote or escaped characters', () {
      for (final (String file, String directive) in [
        ("lib/helper's.dart", 'import "lib/helper\'s.dart";'),
        ("lib/helper's.dart", r"import 'lib/helper\'s.dart';"),
        (r'lib/$generated.dart', r"import 'lib/\$generated.dart';"),
      ]) {
        final _Project project = _project();
        final SourceHashes sources = project.sources;
        project
          ..write(_file, '$directive\nvoid main() {}')
          ..write(file, 'const value = 1;');
        sources.refresh([project.path(_file)]);
        final String? before = sources.hashOf([project.path(_file)]);
        project.write(file, 'const value = 2;');
        sources.refresh([project.path(file)]);
        expect(sources.hashOf([project.path(_file)]), isNot(before), reason: directive);
      }
    });

    test('finds imports fast next to many comments', () {
      final project = _project();
      final sources = project.sources;
      project.write('a_test.dart', "import 'used.dart';\n// import\n${'/* a * b */ /' * 20000}");
      final watch = Stopwatch()..start();
      sources.refresh([project.path('a_test.dart')]);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('finds imports in large generated files and unfinished directives', () {
      final project = _project();
      for (final tail in [
        'import part export ' * 11000,
        "const map = {'part': 0, ${"'word': 42, " * 1100000}};",
        "const text = 'import ${'x' * 16000000}.dart text';",
      ]) {
        final sources = project.sources;
        project.write(_file, "import 'used.dart';\n$tail");
        sources.refresh([project.path(_file)]);
        project.write('used.dart', '1');
        expect(sources.changed(), contains(project.path('used.dart')));
        project.file('used.dart').deleteSync();
      }
    });

    test('covers a file that is missing first', () {
      final project = _project();
      final sources = project.sources;
      project.write('a_test.dart', "import 'later.dart';");
      sources.refresh([project.path('a_test.dart')]);
      final before = sources.hashOf([project.path(_file)]);
      project.write('later.dart', '');
      expect(sources.changed(), {project.path('later.dart')});
      sources.refresh([project.path('later.dart')]);
      expect(sources.hashOf([project.path(_file)]), isNot(before));
    });

    test('is not of a source that changed before it compiled', () {
      final project = _project();
      final sources = project.sources;
      project.write('a_test.dart', "import 'used.dart';");
      project.write('used.dart', '1');
      sources.refresh([project.path('a_test.dart')]);
      project.write('used.dart', '10');
      sources.settle();
      expect(sources.isSettled, isFalse);
      sources
        ..refresh([project.path('used.dart')])
        ..settle();
      expect(sources.isSettled, isTrue);
    });

    for (final (kind, file, content) in [
      ('test that imports the change', _file, "import 'dep.dart'; // fails"),
      ('part of it', 'part.dart', "part of '$_file'; // fails"),
    ]) {
      test('is unknown for a $kind and is saved during the recompile', () {
        final project = _project("import 'dep.dart'; part 'part.dart';");
        project
          ..write('dep.dart', '1')
          ..write('part.dart', "part of '$_file';");
        final before = project.file(file).readAsStringSync();
        final dep = project.path('dep.dart');
        final path = project.path(file);
        final saved = project.load();
        final compiled = {project.path(_file), project.path('part.dart'), dep};
        project.write('dep.dart', '22');
        final next = saved.sources.next([dep], compiled: compiled);
        // The compiler reads it again too, before or after this.
        project.write(file, content);
        saved.sources = next..settle();
        project.record(saved, {0: _pass});
        project.write(file, before);
        expect(project.check().files, isEmpty);

        // Neither the time nor a compile without it tells what the program has.
        saved.sources = saved.sources.next([dep], compiled: compiled)..settle();
        project.record(saved, {0: _pass});
        expect(project.check().files, isEmpty);
        expect(saved.sources.outdated, {path});
        expect(saved.sources.isAsRead(path), isFalse);

        // Only saved again, without another content.
        project.file(file).setLastModifiedSync(DateTime(2020));
        saved.sources = saved.sources.next([dep, ...saved.sources.outdated], compiled: compiled)..settle();
        expect(saved.sources.isAsRead(path), isTrue);
        expect(saved.sources.outdated, isEmpty);
        project.record(saved, {0: _pass});
        expect(project.check().files, [_file]);
        project.file(file).setLastModifiedSync(DateTime(2021));
        expect(saved.sources.outdated, {path});
      });
    }

    test('stays that of the program when a compile fails', () {
      final project = _project("import 'used.dart';");
      project.write('used.dart', '1');
      final test = project.path(_file);
      final used = project.path('used.dart');
      final sources = project.sources..refresh([test]);
      final before = sources.hashOf([test]);
      project
        ..write(_file, "import 'used.dart'; // fails")
        ..write('used.dart', 'broken');
      expect(sources.next([test, used], compiled: {test, used}).hashOf([test]), isNot(before));
      // The test is gone when the next compile is accepted, and back later.
      project.write('used.dart', '1');
      expect(sources.next([used], compiled: {test, used}).hashOf([test]), before);
    });

    test('is not stuck on a file that nothing compiled when that is gone', () {
      final project = _project();
      final test = project.path(_file);
      project.write('sub/draft.dart', '1');
      final edited = (project.sources..refresh([test])).next([project.path('sub/draft.dart')], compiled: {test});
      // One event, which does not name the draft.
      project.directory('sub').renameSync(project.path('sub2'));
      edited.settle();
      expect(edited.isSettled, isFalse);
      final next = edited.next([test], compiled: {test})..settle();
      expect(next.isSettled, isTrue);
      expect(next.changed(), isEmpty);
    });

    test('is of a file as it is when it is imported again', () {
      final project = _project();
      final test = project.path(_file);
      project.write('draft.dart', '1');
      final sources = project.sources..refresh([test, project.path('draft.dart')]);
      project
        ..write('draft.dart', '10')
        ..write(_file, "import 'draft.dart';");
      final next = sources.next([test], compiled: {test});
      expect(next.hashOf([test]), (project.sources..refresh([test])).hashOf([test]));
      project.write('draft.dart', '100');
      next.settle();
      expect(next.isSettled, isFalse);
    });

    test('does not trust the time of a file that changed right before it was read', () {
      final project = _project();
      final sources = project.sources;
      project.write('a_test.dart', '1');
      final file = File(project.path('a_test.dart'));
      final time = file.lastModifiedSync();
      sources.refresh([project.path('a_test.dart')]);
      final before = sources.hashOf([project.path(_file)]);
      final json = jsonDecode(jsonEncode(sources)) as Map<String, dynamic>;
      project.write('a_test.dart', '2');
      file.setLastModifiedSync(time);
      final later = SourceHashes(PackageConfig([]), (_) => false)
        ..restore(json)
        ..refresh([project.path('a_test.dart')]);
      expect(later.hashOf([project.path('a_test.dart')]), isNot(before));
    });

    test('takes nothing from a damaged file', () {
      final sources = _project().sources;
      expect(() {
        sources.restore({
          'a': ['1:1', '1', false, false, <String>[]],
          'b': ['1:1', '1', false, false, <String>[], 1],
        });
      }, throwsA(isA<TypeError>()));
      expect(jsonEncode(sources), '{}');
    });

    test('covers a package that can change below one that never does', () {
      final project = _project("import 'package:pinned/it.dart';");
      project
        ..write('alone_test.dart', "import 'package:other/it.dart';")
        ..write('../dep/lib/it.dart', '1')
        ..write('graph.json', '''
{"packages": [
  {"name": "app", "dependencies": ["dep"], "devDependencies": ["pinned", "other"]},
  {"name": "pinned", "dependencies": ["between"]},
  {"name": "between", "dependencies": ["dep"]},
  {"name": "other", "version": "2.0.0", "dependencies": []},
  {"name": "dep", "dependencies": []}
]}''');
      final packages = PackageConfig([
        for (final (name, directory) in [
          ('pinned', 'pinned'),
          ('between', 'between'),
          ('other', 'other-2.0.0'),
          ('dep', 'dep'),
        ])
          (name: name, root: project.path('../$directory'), lib: withSeparator(project.path('../$directory/lib'))),
        (name: 'app', root: project.root.path, lib: withSeparator(project.path('lib'))),
      ]);
      bool isPinned(String path) => ['pinned', 'between', 'other'].any((it) => path.startsWith(project.path('../$it')));
      Map<String, List<String>> below(String graph) {
        return unpinnedBelow(packages, project.file(graph), isPinned, project: project.root);
      }

      String libOf(String name) {
        return withSeparator(packages.packages.firstWhere((it) => it.name == name).lib);
      }

      final known = below('graph.json');
      expect(known, {
        for (final name in ['pinned', 'between']) libOf(name): [libOf('dep')],
      });
      // Pub touches only the config when nothing in the graph changed.
      project.file('graph.json').setLastModifiedSync(DateTime(2020));
      expect(below('graph.json'), known);
      project.write('old.json', project.file('graph.json').readAsStringSync().replaceAll('2.0.0', '1.0.0'));
      expect(below('old.json'), {
        ...known,
        libOf('other'): [libOf('dep')],
      });
      // Without the project, which nothing would be left of.
      expect(below('missing.json'), {
        for (final name in ['pinned', 'between', 'other']) libOf(name): [libOf('dep')],
      });

      final test = project.path(_file);
      final alone = project.path('alone_test.dart');
      final dep = project.path('../dep/lib/it.dart');
      SourceHashes sources = SourceHashes(packages, isPinned, project: project.root, below: known)
        ..refresh([test, alone]);
      final aloneBefore = sources.hashOf([alone]);
      final hashes = {
        sources.hashOf([test]),
      };
      project.write('../dep/lib/it.dart', '2');
      sources = sources.next([dep], compiled: {test, alone, dep});
      expect(hashes.add(sources.hashOf([test])), isTrue);
      project.write('../dep/lib/new.dart', '1');
      sources = SourceHashes(packages, isPinned, project: project.root, below: known)
        ..restore(jsonDecode(jsonEncode(sources)) as Map<String, dynamic>)
        ..refresh([test, alone]);
      expect(hashes.add(sources.hashOf([test])), isTrue);
      expect(sources.hashOf([alone]), aloneBefore);
    });

    test('leaves out packages that never change', () {
      final project = _project();
      final sources = project.sources;
      project.write('a_test.dart', "import 'pinned/it.dart';");
      project.write('pinned/it.dart', '1');
      sources.refresh([project.path('a_test.dart')]);
      final before = sources.hashOf([project.path(_file)]);
      project.write('pinned/it.dart', '2');
      sources.refresh([project.path('pinned/it.dart')]);
      expect(sources.hashOf([project.path(_file)]), before);
    });
  });
}

const _file = 'a_test.dart';
const _names = ['$_file one', '$_file two'];
const _startsProgram = "void run() => Process.run('dart', ['bin/tool.dart']);";
final _pass = TestResult(1, [], null);
final _failure = TestResult(1, ['failed'], null);

_Project _project([String source = 'void main() {}']) {
  final temp = Directory.systemTemp.createTempSync('hottest_results_');
  addTearDown(() => temp.deleteSync(recursive: true));
  // With the separator of the platform, like the paths of the files below it.
  final root = Directory('${withSeparator(temp.resolveSymbolicLinksSync())}project')..createSync();
  return _Project(root)..write(_file, source);
}

class _Project {
  _Project(this.root);

  final Directory root;

  String path(String name) => file(name).path;
  File get results => file('build/results.json');
  File file(String path) => File.fromUri(root.uri.resolve(path));
  Directory directory(String path) => Directory.fromUri(root.uri.resolve(path));

  void write(String path, String content) {
    file(path)
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
  }

  SourceHashes get sources {
    final dep = root.uri.resolve('../dep/');
    final packages = PackageConfig([
      (name: 'dep', root: withoutSlash(dep.toFilePath()), lib: dep.resolve('lib/').toFilePath()),
      (name: 'app', root: root.path, lib: path('lib/')),
    ]);
    return SourceHashes(packages, (it) => it.contains('pinned'), project: root);
  }

  SavedResults load() {
    final saved = SavedResults(
      results,
      'key',
      'packages',
      sources: sources,
      roots: [root.path],
      configs: const {_file: null},
    )..refresh([file(_file).absolute.path]);
    saved.sources.settle();
    return saved;
  }

  /// Until a run that starts now can tell that nothing changed since.
  Future<void> settle() => Future<void>.delayed(fileTimeLag * 3);

  /// What a test read, [path] itself without its symlinks resolved.
  FileReads reads(ReadKind kind, String path) {
    return FileReads([root.path])..restore(kind, this.path(path), source: _file, isDeclaring: false);
  }

  UnchangedFiles check([String? filter]) => load().check([_file], filter);

  void record(
    SavedResults saved,
    Map<int, TestResult> results, {
    List<String> names = const ['$_file one'],
    FileReads? reads,
    DateTime? start,
  }) {
    final time = start ?? DateTime.now();
    saved.record(
      names: names,
      results: results,
      uncertain: {},
      reads: reads ?? FileReads(saved.roots),
      runStart: time,
      declareStart: time,
    );
  }
}
