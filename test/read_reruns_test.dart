import 'dart:io';

import 'package:hottest/src/reads.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/read_reruns.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:test/test.dart';

/// Which tests rerun for a changed file, without files, workers or waiting.
void main() {
  test('reruns the tests that read the changed file', () async {
    final watch = _Watch({
      'json': (it) => it.read('user.json'),
      'list': (it) => it.read('all', kind: ReadKind.list),
      'tree': (it) => it.read('deep', kind: ReadKind.tree),
      'missing': (it) => it.read('new/later.txt'),
      'none': (it) {},
    });
    await watch.start({'user.json': '1', 'all/one.txt': '1', 'all/sub/two.txt': '1', 'deep/er/one.txt': '1'});
    expect(await watch.save('user.json', '2'), {'json': 1});
    expect(await watch.save('all/one.txt', '2'), {'list': 1});
    // The test only mentions the directory.
    expect(watch.reasons, [(path: 'all', isInDirectory: true)]);
    expect(await watch.save('all/sub/two.txt', '2'), isEmpty);
    expect(await watch.save('deep/er/one.txt', '2'), {'tree': 1});
    expect(await watch.save('new/later.txt', '1'), {'missing': 1});
    expect(await watch.save('README.md', '1'), isEmpty);
    expect(watch.skipped, isEmpty);
  });

  test('names a listed directory once for all changes in it', () async {
    final watch = _Watch({'json': (it) => it.read('user.json'), 'list': (it) => it.read('all', kind: ReadKind.list)});
    await watch.start({'user.json': '1', 'all/one.txt': '1', 'all/two.txt': '1'});
    watch
      ..change('all/one.txt', '2')
      ..change('user.json', '2')
      ..change('all/two.txt', '2');
    expect(await watch.settle(), {'json': 1, 'list': 1});
    expect(watch.reasons, [(path: 'all', isInDirectory: true), (path: 'user.json', isInDirectory: false)]);
  });

  test('names no file as changed that its test writes in every run', () async {
    final watch = _Watch({
      'writes': (it) => it
        ..read('input.json')
        ..write('out.json', it.unique()),
    });
    await watch.start({'input.json': '1'});
    watch.duringNextRun('writes', () {
      expect(watch.reruns.changedReads(), isEmpty);
      watch.change('input.json', '3');
      expect(watch.reruns.changedReads(), {(path: watch.pathOf('input.json'), isInDirectory: false)});
      expect(watch.reruns.changedReads(except: {watch.pathOf('input.json')}), isEmpty);
    });
    expect(await watch.save('input.json', '2'), {'writes': 2});
  });

  test('runs what an interrupted run left with the next change, or alone', () async {
    final watch = _Watch({'reads': (it) => it.read('a.txt'), 'left': (it) {}});
    await watch.start({'a.txt': '1'});
    watch.change('a.txt', '2');
    expect(await watch.settle(carried: {'left'}), {'reads': 1, 'left': 1});
    expect(watch.reasons, [(path: 'a.txt', isInDirectory: false)]);
    watch.change('README.md', '1');
    expect(await watch.settle(carried: {'left'}), {'left': 1});
    expect(watch.reasons, isEmpty);
    watch.change('a.txt', '2');
    expect(await watch.settle(carried: {'left'}), {'left': 1});
  });

  test('Enter runs all tests with the changes so far', () async {
    final watch = _Watch({'reads': (it) => it.read('a.txt')});
    await watch.start({'a.txt': '1'});
    watch.change('a.txt', '2');
    expect(await watch.enter(), isEmpty);
  });

  test('a change from before a test read the file does not matter', () async {
    bool isReading = false;
    final watch = _Watch({
      'late': (it) {
        it.read('a.txt');
        if (isReading) {
          it.read('late.txt');
        }
      },
    });
    await watch.start({'a.txt': '1', 'late.txt': '1'});
    expect(await watch.save('late.txt', '2'), isEmpty);
    isReading = true;
    watch.change('late.txt', '3');
    expect(await watch.settle(carried: {'late'}), {'late': 1});
    expect(await watch.save('a.txt', '2'), {'late': 1});
  });

  test('knows whether a run can have changed a file', () async {
    final watch = _Watch({'writes': (it) => it.write('out.txt', it.unique())});
    watch.duringNextRun('writes', () => expect(watch.reruns.isOfRun(watch.pathOf('out.txt')), isTrue));
    await watch.start({});
    expect(watch.reruns.isOfRun(watch.pathOf('out.txt')), isTrue);
    watch.writeUnseen('out.txt', 'mine');
    expect(watch.reruns.isOfRun(watch.pathOf('out.txt')), isFalse);
  });

  group('a test that writes what it reads', () {
    test('reruns once, and again for a save outside its run', () async {
      final watch = _Watch({
        'writes': (it) => it
          ..read('input.json')
          ..write('out.json', it.unique()),
      });
      expect(await watch.start({'input.json': '0'}), {'writes': 1});
      expect(watch.skipped, {'writes': 'out.json'});
      watch.duringNextRun('writes', () => expect(watch.reruns.outdatedFor({watch.fileOf('writes')}), isEmpty));
      expect(await watch.save('input.json', '1'), {'writes': 1});
      expect(watch.skipped, {'writes': 'out.json'});
      // Someone else can write it now too, so its next change counts again.
      expect(await watch.save('out.json', 'mine'), {'writes': 2});
    });

    for (final isLinux in [true, false]) {
      test('also with a new name in every run, ${isLinux ? 'on Linux' : 'elsewhere'}', () async {
        final watch = _Watch({
          'unique': (it) => it.write('out_${it.unique()}/deep/new.txt', ''),
        }, reportsOnlyTopmost: isLinux);
        expect(await watch.start({}), {'unique': 1});
        expect(watch.skipped.keys, ['unique']);
      });
    }

    for (final wholeSeconds in [false, true]) {
      test('reruns once for late events with new names (whole seconds: $wholeSeconds)', () async {
        int run = 0;
        final watch = _Watch({
          'unique': (it) {
            run++;
            final path = 'out_$run';
            it.read('input.txt');
            it.read(path);
            it.writeUnseen(path, '');
            if (run > 1) {
              final previous = it.pathOf('out_${run - 1}');
              it.afterRun = () => it.reruns.add(previous, isStructural: true);
            }
          },
        });
        watch.wholeSeconds = wholeSeconds;
        // Start a second run before the first output is reported.
        watch.duringNextRun('unique', () => watch.change('input.txt', '2'));
        // One rerun for the input change and one for out_1.
        expect(await watch.start({'input.txt': '1'}), {'unique': 2});
        expect(watch.skipped, {'unique': 'out_2'});
      });
    }

    test('also when another test writes it', () async {
      final watch = _Watch({
        'a': (it) => it
          ..read('b.txt')
          ..write('a.txt', it.unique()),
        'b': (it) => it
          ..read('a.txt')
          ..write('b.txt', it.unique()),
      });
      expect(await watch.start({}), {'a': 1, 'b': 1});
      expect(watch.skipped.keys, unorderedEquals(['a', 'b']));
    });

    test('also while it declares its tests', () async {
      final watch = _Watch({
        'setup': (it) {},
        'other': (it) {},
      }, declare: (it) => it.write('setup.json', it.unique(), source: 'setup'));
      expect(await watch.start({}), {'setup': 1});
      expect(watch.renewals, 1);
      expect(watch.skipped, {'setup': 'setup.json'});
      // Enter runs it without another rerun.
      expect(await watch.enter(carried: {'other'}), {'other': 1});
      expect(watch.skipped, {'setup': 'setup.json'});
    });

    test('says nothing for the same content', () async {
      final watch = _Watch({'noop': (it) => it.write('same.txt', it.contentOf('same.txt'))});
      // It does not know the content of before yet.
      expect(await watch.start({'same.txt': '1'}), {'noop': 1});
      expect(await watch.save('same.txt', '2'), {'noop': 1});
      expect(await watch.save('same.txt', '2'), isEmpty);
      expect(watch.skipped, isEmpty);
    });

    test('reruns nothing for a golden it updated', () async {
      final watch = _Watch({
        'golden': (it) => it
          ..read('input.txt')
          ..write('image.png', it.unique()),
      });
      expect(await watch.start({'input.txt': '1'}), isEmpty);
      expect(await watch.save('input.txt', '2'), {'golden': 1});
      expect(await watch.save('image.png', 'mine'), {'golden': 1});
      expect(await watch.delete('image.png'), {'golden': 1});
      // No test deletes its golden.
      watch.duringNextRun('golden', () => watch.remove('image.png'));
      expect(await watch.save('input.txt', '3'), {'golden': 2});
      expect(watch.skipped, isEmpty);
    });
  });

  group('a save during the run', () {
    test('of the test that read the file reruns it, but does not interrupt', () async {
      final watch = _Watch({'slow': (it) => it.read('data.txt')});
      await watch.start({'data.txt': '1'});
      watch.duringNextRun('slow', () {
        watch.change('data.txt', '3');
        expect(watch.reruns.interruptingRead, isNull);
        expect(watch.reruns.outdatedFor({watch.fileOf('slow')}), {
          (path: watch.pathOf('data.txt'), isInDirectory: false),
        });
      });
      expect(await watch.save('data.txt', '2'), {'slow': 2});
      expect(watch.skipped, isEmpty);
    });

    test('of another test interrupts it, every time', () async {
      final watch = _Watch({'slow': (it) => it.read('slow.txt'), 'other': (it) => it.read('other.txt')});
      await watch.start({'slow.txt': '0', 'other.txt': '0'});
      for (int i = 1; i < 10; i++) {
        watch.duringNextRun('slow', () {
          watch.change('other.txt', '$i');
          expect(watch.reruns.interruptingRead, (path: watch.pathOf('other.txt'), isInDirectory: false));
          expect(watch.reruns.outdatedFor({watch.fileOf('slow')}), isEmpty);
        });
        expect(await watch.save('slow.txt', '$i'), {'slow': 1, 'other': 1});
      }
      expect(watch.skipped, isEmpty);
    });

    test('in a listed directory names that, once', () async {
      final watch = _Watch({'slow': (it) => it.read('slow.txt'), 'list': (it) => it.read('all', kind: ReadKind.list)});
      await watch.start({'slow.txt': '1', 'all/one.txt': '1', 'all/two.txt': '1'});
      final all = (path: watch.pathOf('all'), isInDirectory: true);
      watch.duringNextRun('slow', () {
        watch.change('all/one.txt', '2');
        expect(watch.reruns.interruptingRead, all);
      });
      expect(await watch.save('slow.txt', '2'), {'slow': 1, 'list': 1});
      watch.duringNextRun('list', () {
        watch
          ..change('all/one.txt', '4')
          ..change('all/two.txt', '4');
        expect(watch.reruns.outdatedFor({watch.fileOf('list')}), {all});
      });
      expect(await watch.save('all/one.txt', '3'), {'list': 2});
    });

    test('of two files in turn counts again after a save outside a run', () async {
      final watch = _Watch({
        'both': (it) => it
          ..read('a.txt')
          ..read('b.txt'),
      });
      await watch.start({'a.txt': '0', 'b.txt': '0'});
      for (int i = 0; i < 5; i++) {
        watch.duringNextRun('both', () {
          watch.change('b.txt', 'during $i');
          watch.duringNextRun('both', () => watch.change('a.txt', 'during $i'));
        });
        expect(await watch.save('a.txt', 'save $i'), {'both': 3});
      }
      expect(watch.skipped, isEmpty);
    });

    test('counts in a directory that nothing watched yet', () async {
      final watch = _Watch({'late': (it) => it.read('other/data.txt')});
      watch.duringNextRun('late', () {
        watch.writeUnseen('other/data.txt', '1');
        watch.newDirectories.add(watch.pathOf('other'));
      });
      expect(await watch.start({}), {'late': 1});
    });

    test('of two files in turn counts, until the sixth in a row', () async {
      final watch = _Watch({
        'both': (it) => it
          ..read('a.txt')
          ..read('b.txt'),
      });
      await watch.start({'a.txt': '0', 'b.txt': '0'});
      int saves = 0;
      void saveOther() {
        saves++;
        watch.change(saves.isEven ? 'a.txt' : 'b.txt', 'during $saves');
        watch.duringNextRun('both', saveOther);
      }

      watch.duringNextRun('both', saveOther);
      expect(await watch.save('a.txt', '1'), {'both': 6});
      expect(saves, 6);
      expect(watch.skipped.keys, ['both']);
    });

    test('counts though the test also writes another file itself', () async {
      final watch = _Watch({
        'writes': (it) => it
          ..read('input.txt')
          ..write('out.txt', it.unique()),
      });
      await watch.start({'input.txt': '1'});
      watch.duringNextRun('writes', () => watch.change('input.txt', '3'));
      expect(await watch.save('input.txt', '2'), {'writes': 2});
    });
  });

  group('files that a test reads while it declares its tests', () {
    test('need new workers, once and before the tests run', () async {
      final renewalsAtRun = <int>[];
      final watch = _Watch({
        'cases': (it) {
          it.read('data.txt');
          renewalsAtRun.add(it.renewals);
        },
      }, declare: (it) => it.read('cases.json', source: 'cases'));
      await watch.start({'cases.json': '1', 'data.txt': '1'});
      expect(await watch.save('cases.json', '2'), {'cases': 1});
      expect(await watch.save('data.txt', '2'), {'cases': 1});
      expect(renewalsAtRun, [0, 1, 1]);
    });

    test('are any file until new workers tell which', () async {
      final watch = _Watch({
        'many': (it) {},
      }, declare: (it) => it.read('cases.json', source: 'many', isComplete: it.renewals > 0));
      await watch.start({'cases.json': '1'});
      expect(await watch.save('any.txt', '1'), {'many': 1});
      expect(await watch.save('any.txt', '2'), isEmpty);
      expect(await watch.save('cases.json', '2'), {'many': 1});
    });

    test('count when they were saved before anything watched them', () async {
      for (final file in ['cases.json', 'cases.png']) {
        final watch = _Watch(
          {'cases': (it) {}},
          declare: (it) {
            it.read(file, source: 'cases');
            if (it.renewals == 0) {
              it.writeUnseen(file, 'saved');
              it.passTime(const Duration(milliseconds: 200));
            }
          },
        );
        expect(await watch.start({file: '1'}), {'cases': 1}, reason: file);
        expect(watch.renewals, 1, reason: file);
        expect(await watch.settle(), isEmpty, reason: file);
      }
    });

    test('rerun each test file that a config wraps', () async {
      final watch = _Watch(
        {'a': (it) {}, 'b': (it) {}, 'none': (it) {}},
        config: {'a', 'b'},
        declare: (it) => it.read('config.json', source: 'flutter_test_config.dart'),
      );
      await watch.start({'config.json': '1'});
      expect(await watch.save('config.json', '2'), {'a': 1, 'b': 1});
      expect(watch.renewals, 1);
    });
  });

  test('ignores an identical save of a file first read after it changed between runs', () async {
    final watch = _Watch({
      'data': (it) {
        it.read('input.txt');
        if (it.contentOf('input.txt') == '2') {
          it.read('data.txt');
        }
      },
    });
    await watch.start({'input.txt': '1'});
    expect(await watch.save('data.txt', 'a'), isEmpty);
    expect(await watch.save('input.txt', '2'), {'data': 1});
    expect(await watch.save('data.txt', 'a'), isEmpty);
    expect(await watch.save('data.txt', 'b'), {'data': 1});
  });

  test('ignores a save without a change', () async {
    final watch = _Watch({'data': (it) => it.read('data.txt')});
    await watch.start({'data.txt': '1'});
    expect(await watch.save('data.txt', '1'), isEmpty);
    expect(await watch.save('data.txt', '2'), {'data': 1});
  });

  test('notices the content of before after another directory was there', () async {
    final watch = _Watch({'data': (it) => it.read('fixtures/data.txt')});
    await watch.start({'fixtures/data.txt': 'A'});
    // The event names only the directory.
    watch.writeUnseen('fixtures/data.txt', 'B');
    watch.reruns.add(watch.pathOf('fixtures'), isStructural: true, isDirectory: true);
    expect(await watch.settle(), {'data': 1});
    expect(await watch.save('fixtures/data.txt', 'A'), {'data': 1});
  });

  test('changes in hidden directories matter only to tests that name them', () async {
    final watch = _Watch({
      'hidden': (it) => it.read('.tool/read.txt'),
      'tree': (it) => it.read('', kind: ReadKind.tree),
    });
    watch.unknown.add('crash');
    await watch.start({'.tool/read.txt': '1', '.tool/state': '1', 'input.txt': '1'});
    expect(await watch.save('.tool/state', '2'), isEmpty);
    expect(await watch.save('.tool/.lock/owner', '2'), isEmpty);
    expect(await watch.delete('.lock'), isEmpty);
    expect(await watch.save('.tool/read.txt', '2'), {'hidden': 1});
    expect(await watch.save('sub/.env', '1'), {'tree': 1, 'crash': 1});
    expect(await watch.save('input.txt', '2'), {'tree': 1, 'crash': 1});
    expect(await watch.save('build/out.txt', '1'), isEmpty);
  });

  test('macOS reports a save again, and changes from before the session', () async {
    final watch = _Watch({'reads': (it) => it.read('data.txt')}, isMacOS: true);
    watch.writeUnseen('data.txt', '1');
    watch.passTime(const Duration(minutes: 1));
    await watch.start({});
    expect(watch.reruns.add(watch.pathOf('data.txt'), isStructural: true), isFalse);
    expect(await watch.save('data.txt', '2'), {'reads': 1});
    expect(watch.reruns.add(watch.pathOf('data.txt'), isStructural: false), isFalse);
  });
}

/// A `--watch` session whose tests are functions, on files and a clock that
/// exist only in here.
class _Watch extends ReadFiles {
  _Watch(this._tests, {this.declare, this._config = const {}, this._isMacOS = false, this._reportsOnlyTopmost = false});

  final Map<String, void Function(_Watch it)> _tests;

  /// What all test files do while they declare their tests.
  final void Function(_Watch it)? declare;

  /// The tests that a `flutter_test_config.dart` wraps.
  final Set<String> _config;
  final bool _isMacOS;

  /// Whether a new directory hides the events of what is in it, like on Linux.
  final bool _reportsOnlyTopmost;

  static final String _root = Platform.isWindows ? r'C:\app' : '/app';

  final FileReads _reads = FileReads([_root]);
  final FileRunWindows _windows = FileRunWindows();
  final Map<String, ({String content, DateTime at})> _files = {};

  /// Tests that ended before they told what they read.
  final Set<String> unknown = {};

  /// Those that are watched only after the current run.
  final Set<String> newDirectories = {};

  bool wholeSeconds = false;
  DateTime _time = DateTime(2026);
  late ReadReruns reruns;
  bool _isDeclaring = false;
  String _running = '';
  final Map<String, void Function()> _duringNextRun = {};
  void Function()? afterRun;
  int _unique = 0;

  /// How often new workers declared the tests.
  int renewals = 0;

  final Map<String, int> _runs = {};

  /// The changed files that hottest names for the last run.
  List<ChangedRead> reasons = [];

  /// Those that did not rerun at last, by the path that changed.
  Map<String, String> skipped = {};

  String unique() => '${_unique++}';
  String pathOf(String path) => path.isEmpty ? _root : [_root, ...path.split('/')].join(Platform.pathSeparator);
  String fileOf(String test) => _tests.containsKey(test) || unknown.contains(test) ? 'test/${test}_test.dart' : test;
  String _nameOf(String file) => _tests.keys.followedBy(unknown).firstWhere((it) => fileOf(it) == file);
  String _relative(String path) => path.substring(_root.length + 1).replaceAll(Platform.pathSeparator, '/');
  Set<String> get _testFiles => {for (final test in _tests.keys.followedBy(unknown)) fileOf(test)};
  String contentOf(String path) => _files[pathOf(path)]!.content;
  void passTime(Duration duration) => _time = _time.add(duration);
  void duringNextRun(String test, void Function() body) => _duringNextRun[test] = body;

  void read(String path, {ReadKind kind = ReadKind.path, String? source, bool isComplete = true}) {
    _reads.add({
      'source': fileOf(source ?? _running),
      'declaring': _isDeclaring,
      'isComplete': isComplete,
      for (final it in ReadKind.values) it.name: [if (it == kind) pathOf(path)],
    });
  }

  void writeUnseen(String path, String content) {
    passTime(const Duration(milliseconds: 10));
    _files[pathOf(path)] = (content: content, at: _time);
  }

  /// What a test writes. It makes a [File] for it, which counts as a read.
  void write(String path, String content, {String? source}) {
    read(path, source: source);
    change(path, content);
  }

  /// What anything else writes.
  void change(String path, String content) {
    final segments = path.split('/');
    final newDirectories = [
      for (int i = 1; i < segments.length; i++)
        if (pathOf(segments.take(i).join('/')) case final it when typeOf(it) == FileSystemEntityType.notFound) it,
    ];
    final isNew = !_files.containsKey(pathOf(path));
    writeUnseen(path, content);
    final reported = _reportsOnlyTopmost ? newDirectories.take(1) : newDirectories;
    for (final directory in reported) {
      reruns.add(directory, isStructural: true, isDirectory: true);
    }
    if (reported.isEmpty || !_reportsOnlyTopmost) {
      reruns.add(pathOf(path), isStructural: isNew);
    }
  }

  /// Declares and runs all tests, returns what reran after that.
  Future<Map<String, int>> start(Map<String, String> files) async {
    for (final MapEntry(key: path, value: content) in files.entries) {
      writeUnseen(path, content);
    }
    passTime(const Duration(seconds: 5));
    reruns = ReadReruns(
      reads: _reads,
      windows: _windows,
      testFiles: _testFiles,
      configOf: (file) => _config.map(fileOf).contains(file) ? 'flutter_test_config.dart' : null,
      isAsCompiled: (_) => false,
      files: this,
      now: () => _time,
      isMacOS: _isMacOS,
    );
    await _declare();
    await _run(_testFiles);
    return settle();
  }

  /// Runs all tests, returns what reran after that.
  Future<Map<String, int>> enter({Set<String> carried = const {}}) async {
    await reruns.rerunAll(onTaken: (_) {}, declareAgain: _declare, run: () => _run(_testFiles));
    return settle(carried: carried);
  }

  Future<Map<String, int>> save(String path, String content) {
    change(path, content);
    return settle();
  }

  void remove(String path) {
    passTime(const Duration(milliseconds: 10));
    _files.remove(pathOf(path));
    reruns.add(pathOf(path), isStructural: true);
  }

  Future<Map<String, int>> delete(String path) {
    remove(path);
    return settle();
  }

  /// How often each test runs until no change is left. The [carried] ones did
  /// not run before.
  Future<Map<String, int>> settle({Set<String> carried = const {}}) async {
    _runs.clear();
    skipped = {};
    Set<String> left = carried.map(fileOf).toSet();
    do {
      await reruns.rerunReaders(
        carried: left,
        onTaken: (taken) => skipped = {
          for (final MapEntry(key: file, value: path) in taken.skipped.entries) _nameOf(file): _relative(path),
        },
        declareAgain: _declare,
        run: (files, changed) {
          reasons = [for (final read in changed) (path: _relative(read.path), isInDirectory: read.isInDirectory)];
          return _run(files);
        },
      );
      left = {};
      expect(_runs.values.every((count) => count < 20), isTrue, reason: 'reruns without an end: $_runs');
    } while (reruns.hasReaders);
    // Later than what counts as a change of the run.
    passTime(const Duration(seconds: 2));
    return {..._runs};
  }

  /// The workers: declare the tests.
  Future<void> _declare() => reruns.declare(({required inNewWorkers}) async {
    if (inNewWorkers) {
      renewals++;
    }
    _isDeclaring = true;
    declare?.call(this);
    passTime(const Duration(milliseconds: 10));
    _isDeclaring = false;
  });

  /// The workers: run the tests of [files], one after the other.
  Future<void> _run(Set<String> files) async {
    passTime(const Duration(milliseconds: 100));
    await reruns.run(
      () async {
        for (final test in files.map(_nameOf)) {
          _running = test;
          _runs.update(test, (count) => count + 1, ifAbsent: () => 1);
          _windows.startFile(fileOf(test), _time);
          if (unknown.contains(test)) {
            _reads.addUnknown(fileOf(test));
          }
          _tests[test]?.call(this);
          _duringNextRun.remove(test)?.call();
          passTime(const Duration(milliseconds: 10));
          _windows.endFile(fileOf(test), _time);
          passTime(const Duration(milliseconds: 1));
        }
      },
      watchReads: () {
        final added = {...newDirectories};
        newDirectories.clear();
        return added;
      },
      onChange: reruns.add,
    );
    afterRun?.call();
    afterRun = null;
  }

  @override
  FileTimes? timesOf(String path) {
    final file = _files[path];
    if (file == null) {
      return null;
    }
    DateTime at = file.at;
    if (wholeSeconds) {
      at = at.copyWith(millisecond: 0, microsecond: 0);
    }
    return (modified: at, changed: at);
  }

  @override
  FileDigest? digestOf(String path) {
    final file = _files[path];
    return file == null ? null : (length: file.content.length, hash: file.content.hashCode);
  }

  @override
  FileSystemEntityType typeOf(String path) {
    if (_files.containsKey(path)) {
      return FileSystemEntityType.file;
    }
    final isDirectory = _files.keys.any((it) => it.startsWith('$path${Platform.pathSeparator}'));
    return isDirectory ? FileSystemEntityType.directory : FileSystemEntityType.notFound;
  }
}
