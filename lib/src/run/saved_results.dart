import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/embedded_sources.dart';
import 'package:hottest/src/package_kernels.dart';
import 'package:hottest/src/project/build_hooks.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/project/test_assets.dart';
import 'package:hottest/src/reads.dart';
import 'package:hottest/src/report/console.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/import_graph.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:hottest/src/test_report.dart';

/// Which tests passed, and with what, kept for `--skip-unchanged` of a later
/// run.
///
/// A passed test counts as long as its test file, all it imports, what it read
/// and everything all tests depend on, like the packages, stay as they were.
/// Whatever can't be told counts as changed.
class SavedResults {
  SavedResults(this._file, this._key, {required this.sources, required this.roots, required this.configs}) {
    _load();
  }

  /// Those of the project in the current directory. Before the compile, so the
  /// compiler can only read newer sources, never older ones.
  factory SavedResults.load(Sdk sdk, Options options, PackageConfig packages, List<String> testFiles) {
    final assets = sdk.isFlutter ? assetFingerprint() : '';
    final configs = {for (final file in testFiles) file: sdk.isFlutter ? configOf(file) : null};
    return SavedResults(
      File('$outDir/results.json'),
      stableHash([
        hottestVersion,
        embeddedSources.values.join(),
        ...compileFlags(sdk, options),
        fileStamp(File(sdk.dart)),
        // A new Flutter can come with the same Dart.
        for (final file in ['version', 'bin/cache/flutter.version.json']) '${digestOfFile('${sdk.flutterRoot}/$file')}',
        options.isolation.name,
        '${options.isolateFonts} ${options.allowNetwork} ${options.dartFlags}',
        ...options.tags,
        '',
        ...options.excludeTags,
        Platform.environment['PATH'] ?? '',
        for (final package in packages.packages) '${package.name} ${package.root}',
        for (final path in ['pubspec.yaml', 'dart_test.yaml', ?nativeAssetsFile?.path]) '${digestOfFile(path)}',
        assets,
      ]),
      sources: SourceHashes(packages, (path) => isPinnedPath(path, sdk)),
      roots: readRoots(sdk, packages),
      configs: configs,
    )..refresh([
      for (final file in testFiles) _absolute(file),
      for (final it in configs.values.nonNulls) _absolute(it),
    ]);
  }

  static const _version = 3;

  /// How many states of its files a test file is kept with, to know it again
  /// when a change is taken back or another branch checked out.
  static const _maxRuns = 5;

  final File _file;
  final String _key;
  final SourceHashes sources;

  /// Where a read counts, see [FileReads].
  final List<String> roots;

  /// The `flutter_test_config.dart` of each test file.
  final Map<String, String?> configs;

  /// The runs of each test file, each with other sources or reads, the last
  /// one first.
  Map<String, List<_Run>> _runs = {};

  /// The run of each unchanged file that shows it, see [check].
  final _unchanged = <String, _Run>{};

  void _load() {
    try {
      final json = jsonDecode(_file.readAsStringSync()) as Map<String, dynamic>;
      if (json['version'] != _version) {
        return;
      }
      sources.restore(json['sources'] as Map<String, dynamic>);
      _runs = {
        for (final MapEntry(:key, :value) in (json['files'] as Map<String, dynamic>).entries)
          key: [for (final run in value as List) _Run.fromJson(run as Map<String, dynamic>)],
      };
    } on Object {
      // None yet, or one that another version or a full disk left behind.
    }
  }

  /// Reads [paths] again, and what they import for the first time. Before they
  /// compile, so the hashes are never of newer files than the tests ran with.
  void refresh(Iterable<String> paths) => sources.refresh(paths);

  /// What [testFile] runs with, without what it reads.
  String fingerprintOf(String testFile) {
    final config = configs[testFile];
    return '$_key ${sources.hashOf([_absolute(testFile), if (config != null) _absolute(config)])}';
  }

  /// Which of [testFiles] can be left out, as their tests that match [filter]
  /// all passed and would run with the same again, and why the others run.
  UnchangedFiles check(Iterable<String> testFiles, String? filter) {
    final reads = _ReadHashes(roots);
    final skipped = <String, int>{};
    final reasons = <RunReason, int>{};
    for (final file in testFiles) {
      final runs = _runs[file] ?? const [];
      final current = runs.where((it) => _isCurrent(it, fingerprintOf(file), reads)).firstOrNull;
      bool isSelected(String name) => filter == null || name.contains(filter);
      final selected = current?.tests.where(isSelected).toSet();
      if (current != null && current.passed.containsAll(selected!)) {
        _unchanged[file] = current;
        skipped[file] = selected.length;
        continue;
      }
      final reason = switch (current) {
        null => runs.isEmpty ? RunReason.isNew : RunReason.changed,
        _ => current.failed.any(selected!.contains) ? RunReason.failed : RunReason.isNew,
      };
      reasons.update(reason, (it) => it + 1, ifAbsent: () => 1);
    }
    return UnchangedFiles(skipped, reasons);
  }

  static bool _isCurrent(_Run run, String fingerprint, _ReadHashes reads) =>
      run.fingerprint == fingerprint && run.reads.every((it) => reads.of(it.kind, it.path) == it.hash);

  /// Whether [testFile] ever loaded, also with other sources.
  bool hasLoaded(String testFile) => _runs[testFile]?.isNotEmpty ?? false;

  /// The names of the tests of [testFile] that passed, when it is unchanged.
  Iterable<String> passedOf(String testFile) => _unchanged[testFile]?.passed ?? const [];

  /// Tells [into] what the tests of the unchanged [testFiles] read when they ran.
  void restoreReads(Iterable<String> testFiles, FileReads into) {
    for (final file in testFiles) {
      for (final read in _unchanged[file]?.reads ?? const <_Read>[]) {
        into.restore(read.kind, read.path, source: read.source, isDeclaring: read.isDeclaring);
      }
    }
  }

  /// Keeps the results of a run that started at [runStart]: the [results] of
  /// the [declared] tests of each file, by their names. A flaky one counts as
  /// failed, it runs again. Nothing is kept of the [uncertain] files, which did
  /// not load or failed as a whole.
  void record({
    required Map<String, Set<String>> declared,
    required Map<String, TestOutcome> results,
    required Set<String> uncertain,
    required FileReads reads,
    required DateTime runStart,
  }) {
    // Times of files can lag behind the clock. Windows tells whole seconds only.
    final lag = Duration(milliseconds: Platform.isWindows ? 1000 : 20);
    final now = _ReadHashes(roots, notAfter: runStart.subtract(lag));
    final before = _ReadHashes(roots);
    // Another hottest can have saved other files meanwhile.
    _load();
    // Whatever was known of the files as they are now no longer holds.
    void forget(String file) => _runs[file]?.removeWhere((it) => it.fingerprint == fingerprintOf(file));
    uncertain.forEach(forget);
    declared.forEach((file, tests) {
      if (uncertain.contains(file)) {
        return;
      }
      final ran = tests.where(results.containsKey).toSet();
      final passedNow = {
        for (final it in ran)
          if (results[it] case TestOutcome.passed || TestOutcome.skipped) it,
      };
      final fingerprint = fingerprintOf(file);
      final runs = _runs[file] ??= [];
      if (ran.isEmpty && runs.any((it) => it.fingerprint == fingerprint)) {
        // None of its tests ran.
        return;
      }
      final sources = {file, ?configs[file]};
      if (reads.isUnknown(sources)) {
        forget(file);
        return;
      }
      final hashed = <_Read>{};
      for (final (:kind, :path, :source, :isDeclaring) in reads.readsOf(sources)) {
        final hash = now.of(kind, path);
        if (hash == null) {
          // Changed since the run started, by the test or after it read it.
          forget(file);
          return;
        }
        hashed.add((kind: kind, path: path, source: source, isDeclaring: isDeclaring, hash: hash));
      }
      final same = runs.where((it) => _isCurrent(it, fingerprint, before)).toList();
      final others = runs.where((it) => !same.contains(it) && it.passed.containsAll(it.tests));
      _runs[file] = [
        _Run(
          fingerprint: fingerprint,
          tests: tests,
          passed: {for (final it in same) ...it.passed.difference(ran), ...passedNow},
          failed: {for (final it in same) ...it.failed.difference(ran), ...ran.difference(passedNow)},
          reads: {for (final it in same) ...it.reads, ...hashed},
        ),
        ...others.take(_maxRuns - 1),
      ];
    });
    _save();
  }

  void _save() {
    final json = jsonEncode({'version': _version, 'files': _runs, 'sources': sources});
    try {
      // Never half of one, for a hottest that reads it now.
      final temporary = File('${_file.path}.$pid')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(json);
      temporary.renameSync(_file.path);
    } on FileSystemException {
      // The tests run again next time.
    }
  }
}

/// Why `--skip-unchanged` runs a test file.
enum RunReason {
  changed('changed'),
  failed('failed before'),
  isNew('without a result');

  const RunReason(this.label);

  final String label;
}

/// What [SavedResults.check] found: the [skipped] files with how many tests
/// each, and how many files run for each of the [reasons].
class UnchangedFiles {
  const UnchangedFiles([this.skipped = const {}, this.reasons = const {}]);

  final Map<String, int> skipped;
  final Map<RunReason, int> reasons;

  int get tests => skipped.values.fold(0, (sum, it) => sum + it);

  /// `skipped 27 unchanged test files with 180 passed tests`.
  String describeSkipped() =>
      'skipped ${_count(skipped.length, 'unchanged test file')} with ${_count(tests, 'passed test')}';

  /// `running 30 test files: 28 changed, 2 failed before`.
  String describeRunning() {
    final parts = [
      for (final reason in RunReason.values)
        if (reasons[reason] case final count?) '$count ${reason.label}',
    ];
    return 'running ${_count(reasons.values.fold(0, (sum, it) => sum + it), 'test file')}: ${parts.join(', ')}';
  }

  static String _count(int count, String what) => '$count $what${count == 1 ? '' : 's'}';
}

String _absolute(String path) => File(path).absolute.uri.toFilePath();

/// Whether [path] never changes: in the pub cache or the Flutter SDK.
bool isPinnedPath(String path, Sdk sdk) {
  final separator = Platform.pathSeparator;
  return path.contains('${separator}hosted$separator') ||
      (sdk.flutterRoot != null && path.startsWith(withSeparator(sdk.flutterRoot!)));
}

/// The project and its path dependencies, where the files that tests read
/// count.
List<String> readRoots(Sdk sdk, PackageConfig packages) => [
  Directory.current.path,
  for (final package in packages.packages)
    if (!isPinnedPath(withSeparator(package.root), sdk)) package.root,
];

typedef _Read = ({ReadKind kind, String path, String source, bool isDeclaring, String hash});

class _Run {
  _Run({
    required this.fingerprint,
    required this.tests,
    required this.passed,
    required this.failed,
    required this.reads,
  });

  factory _Run.fromJson(Map<String, dynamic> json) => _Run(
    fingerprint: json['fingerprint'] as String,
    tests: (json['tests'] as List).cast<String>().toSet(),
    passed: (json['passed'] as List).cast<String>().toSet(),
    failed: (json['failed'] as List).cast<String>().toSet(),
    reads: {
      for (final [kind, path, source, isDeclaring, hash] in (json['reads'] as List).cast<List<dynamic>>())
        (
          kind: ReadKind.values.byName(kind as String),
          path: path as String,
          source: source as String,
          isDeclaring: isDeclaring as bool,
          hash: hash as String,
        ),
    },
  );

  final String fingerprint;

  /// All tests that the file declares, also those that did not run.
  final Set<String> tests;
  final Set<String> passed;
  final Set<String> failed;
  final Set<_Read> reads;

  Map<String, Object> toJson() => {
    'fingerprint': fingerprint,
    'tests': [...tests],
    'passed': [...passed],
    'failed': [...failed],
    'reads': [
      for (final it in reads) [it.kind.name, it.path, it.source, it.isDeclaring, it.hash],
    ],
  };
}

/// The state of what tests read, each looked at once.
class _ReadHashes {
  _ReadHashes(this._roots, {this.notAfter});

  final List<String> _roots;

  /// What changed from then on has no hash, nobody knows which state the test
  /// saw.
  final DateTime? notAfter;
  final _hashes = <(ReadKind, String), String?>{};

  String? of(ReadKind kind, String path) => _hashes.putIfAbsent((kind, path), () {
    try {
      return switch (kind) {
        ReadKind.path => _file(path),
        ReadKind.list => _entries(path, isRecursive: false),
        ReadKind.tree => _entries(path, isRecursive: true),
      };
    } on FileSystemException {
      return null;
    }
  });

  bool _isTooNew(FileStat stat) => notAfter != null && !stat.modified.isBefore(notAfter!);

  String? _file(String path) {
    final real = realPath(path);
    final stat = File(real).statSync();
    if (stat.type == FileSystemEntityType.notFound) {
      // Deleted just now, which the time of its directory tells.
      return _isTooNew(File(real).parent.statSync()) ? null : 'missing';
    }
    if (stat.type == FileSystemEntityType.directory) {
      return 'directory';
    }
    if (_isTooNew(stat)) {
      return null;
    }
    final digest = digestOfFile(real);
    // Too large to read, or no regular file.
    return digest == null ? fileStamp(File(real)) : '${digest.length}:${digest.hash}';
  }

  String? _entries(String path, {required bool isRecursive}) {
    final directory = Directory(path);
    if (!directory.existsSync()) {
      return _file(path);
    }
    final names = <String>[];
    final open = [directory];
    while (open.isNotEmpty) {
      final it = open.removeLast();
      if (_isTooNew(it.statSync())) {
        return null;
      }
      for (final entity in it.listSync(followLinks: false)) {
        final isDirectory = entity is Directory;
        if (!isVisibleBelow(path, entity.path, isDirectory: isDirectory) || !isReadInScope(entity.path, _roots)) {
          continue;
        }
        names.add('${entity.path}${isDirectory ? '/' : ''}');
        if (isDirectory && isRecursive) {
          open.add(entity);
        }
      }
    }
    return stableHash(names..sort());
  }
}

/// The tests of each file, by the [names] of all tests.
Map<String, Set<String>> testsByFile(Iterable<String> names) {
  final byFile = <String, Set<String>>{};
  for (final name in names) {
    (byFile[splitTestName(name).$1] ??= {}).add(name);
  }
  return byFile;
}

/// A Dart file: when it was read, the hash of its path and content, what it
/// imports, which test files it names, and whether it starts another program.
class _Source {
  _Source({
    required this.stamp,
    required this.hash,
    this.imports = const [],
    this.namedTests = const [],
    this.startsProgram = false,
  });

  final String stamp;
  final int hash;
  final List<String> imports;
  final List<String> namedTests;
  final bool startsProgram;
}

/// The sources of the project and its path dependencies, to tell for a test
/// file whether anything it imports changed.
///
/// The imports come from a search in the text, which finds too much rather
/// than too little. A conditional import counts with all its files.
class SourceHashes {
  SourceHashes(this._packages, this._isPinned);

  final PackageConfig _packages;
  final bool Function(String path) _isPinned;
  final _sources = <String, _Source>{};

  /// Those of an earlier run, right as long as the file has the same stamp.
  final _saved = <String, _Source>{};

  /// The hash of all Dart files of the project, once one starts a program.
  int _programs = 0;

  void restore(Map<String, dynamic> json) {
    json.forEach((path, value) {
      final [stamp, hash, startsProgram, namedTests, ...imports] = value as List<dynamic>;
      _saved[path] = _Source(
        stamp: stamp as String,
        hash: int.parse(hash as String),
        startsProgram: startsProgram as bool,
        imports: imports.cast(),
        namedTests: (namedTests as List).cast(),
      );
    });
  }

  Map<String, Object> toJson() => {
    for (final MapEntry(key: path, value: it) in {..._saved, ..._sources}.entries)
      path: [it.stamp, '${it.hash}', it.startsProgram, it.namedTests, ...it.imports],
  };

  /// Reads [paths] again, and what they import for the first time.
  void refresh(Iterable<String> paths) {
    paths.forEach(_sources.remove);
    _readAll(paths);
    if (_sources.values.any((it) => it.startsProgram)) {
      final all = _dartFiles();
      _readAll(all);
      // A test that nothing names is no part of another program.
      final namedBy = <String, Set<String>>{};
      _sources.forEach((path, source) {
        for (final name in source.namedTests) {
          (namedBy[name] ??= {}).add(path);
        }
      });
      bool isUsed(String path) =>
          !path.endsWith('_test.dart') || (namedBy[baseName(path)]?.any((it) => it != path) ?? false);
      _programs = all.where(isUsed).fold(0, (sum, path) => sum + _sources[path]!.hash);
    }
  }

  void _readAll(Iterable<String> paths) {
    final open = [...paths];
    while (open.isNotEmpty) {
      final path = open.removeLast();
      if (!_sources.containsKey(path)) {
        open.addAll((_sources[path] = _read(path)).imports);
      }
    }
  }

  /// The files that changed since they were read.
  Set<String> changed() => {
    for (final MapEntry(key: path, value: it) in _sources.entries)
      if (fileStamp(File(path)) != it.stamp) path,
  };

  _Source _read(String path) {
    final stamp = fileStamp(File(path));
    if (_saved[path] case final saved? when saved.stamp == stamp) {
      return saved;
    }
    final Uint8List bytes;
    try {
      bytes = File(path).readAsBytesSync();
    } on FileSystemException {
      return _Source(stamp: stamp, hash: _hash(utf8.encode('$path missing')));
    }
    final source = utf8.decode(bytes, allowMalformed: true);
    return _Source(
      stamp: stamp,
      hash: _hash(bytes, _hash(utf8.encode(path))),
      imports: _importsOf(path, source),
      namedTests: {for (final it in _testName.allMatches(source)) it[0]!}.toList(),
      startsProgram: startsDartProgram(source),
    );
  }

  static final _directive = RegExp(r'\b(?:import|export|part)\b[^;]*;');

  /// Consumes only the first quote, an apostrophe in a comment hides nothing.
  static final _string = RegExp(r'''(['"])(?=([^'"\n]+)\1)''');

  static final _testName = RegExp(r'[\w.-]+_test\.dart\b');

  List<String> _importsOf(String path, String source) {
    final base = File(path).uri;
    return {
      for (final directive in _directive.allMatches(source))
        for (final string in _string.allMatches(directive[0]!))
          if (string[2]!.endsWith('.dart'))
            if (_pathOf(base, string[2]!) case final imported? when !_isPinned(imported)) imported,
    }.toList();
  }

  /// Null for what no file can have as its path, like some text in quotes.
  String? _pathOf(Uri base, String import) {
    final uri = Uri.tryParse(import);
    try {
      return uri == null ? null : _packages.pathOf(base.resolveUri(uri));
      // Uri throws it for a character that Windows does not take.
      // ignore: avoid_catching_errors
    } on UnsupportedError {
      return null;
    }
  }

  static int _hash(List<int> bytes, [int seed = 0x14650fb0739d0383]) {
    var hash = seed;
    for (var i = 0; i < bytes.length; i++) {
      hash = (hash ^ bytes[i]) * 0x100000001b3;
    }
    // Sums of these should differ in all bits.
    hash = (hash ^ (hash >>> 32)) * 0x4cf5ad432745937f;
    return hash ^ (hash >>> 29);
  }

  /// A hash of [roots] and everything they import, in any order.
  String hashOf(List<String> roots) {
    final visited = {...roots};
    final open = [...roots];
    var sum = 0;
    var startsProgram = false;
    while (open.isNotEmpty) {
      final source = _sources[open.removeLast()];
      if (source == null) {
        continue;
      }
      sum += source.hash;
      startsProgram |= source.startsProgram;
      for (final imported in source.imports) {
        if (visited.add(imported)) {
          open.add(imported);
        }
      }
    }
    return '$sum${startsProgram ? ' $_programs' : ''}';
  }

  /// Those of the project, another program can need each.
  static List<String> _dartFiles() {
    final files = <String>[];
    final open = [Directory.current];
    while (open.isNotEmpty) {
      for (final entity in open.removeLast().listSync(followLinks: false)) {
        final name = baseName(entity.path);
        if (entity is Directory && !name.startsWith('.') && name != 'build') {
          open.add(entity);
        } else if (entity is File && name.endsWith('.dart')) {
          files.add(entity.path);
        }
      }
    }
    return files;
  }
}
