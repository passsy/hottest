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
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:hottest/src/test_report.dart';

export 'package:hottest/src/project/package_config.dart' show pinnedPaths;

final _hottest = stableHash([hottestVersion, ...embeddedSources.values]);

/// Which tests passed, and with what, kept for `--skip-unchanged` of a later
/// run.
///
/// A passed test counts as long as its test file, all it imports, what it read
/// and everything all tests depend on, like the packages, stay as they were.
/// Whatever can't be told counts as changed.
class SavedResults {
  SavedResults(
    this._file,
    this._key,
    this._packages, {
    required this.sources,
    required this.roots,
    required this.configs,
  }) {
    _load();
  }

  /// Those of the project in the current directory. Before the compile, so the
  /// compiler can only read newer sources, never older ones.
  factory SavedResults.load(
    Sdk sdk,
    Options options,
    PackageConfig packages,
    List<String> testFiles,
    Map<String, String>? testConfig,
  ) {
    final Map<String, String?> configs = {
      for (final String file in testFiles) file: sdk.isFlutter ? configOf(file) : null,
    };
    final Map<String, dynamic> packageConfig =
        jsonDecode(File(packageConfigPath).readAsStringSync()) as Map<String, dynamic>;
    final bool Function(String path) isPinned = pinnedPaths(sdk, pubCache: packages.pubCache);
    final File graph = File('${File(packageConfigPath).parent.path}/package_graph.json');
    final Map<String, List<String>> below = unpinnedBelow(packages, graph, isPinned, project: Directory.current);
    // Without the time when pub wrote it.
    final String packagesHash = stableHash([Directory.current.path, jsonEncode(packageConfig['packages'])]);
    return SavedResults(
        File('$outDir/results.json'),
        stableHash([
          _hottest,
          jsonEncode(testConfig),
          ...compileFlags(sdk, options),
          ...sdkKey(sdk),
          options.isolation.name,
          '${options.isolateFonts} ${options.allowNetwork} ${options.dartFlags}',
          ...options.tags,
          '',
          ...options.excludeTags,
          packagesHash,
          for (final String path in ['pubspec.yaml', ?nativeAssetsFile?.path]) '${digestOfFile(realPath(path))}',
          // A build hook writes a new library to the same path.
          for (final String path in _nativeLibraries()) '${digestOfFile(realPath(path)) ?? fileStamp(File(path))}',
        ]),
        stableHash([packagesHash, jsonEncode(below)]),
        sources: SourceHashes(packages, isPinned, below: below),
        roots: _readRoots(packages, isPinned),
        configs: configs,
      )
      ..refreshAssets(sdk)
      ..refresh([
        for (final file in testFiles) _absolute(file),
        for (final it in configs.values.nonNulls) _absolute(it),
      ]);
  }

  static const _version = 9;

  /// How many runs of a test file are kept, each with another state of its files
  /// or other selected tests, to know it again when a change is taken back or
  /// another branch checked out.
  static const _maxRuns = 5;

  final File _file;
  final String _key;

  /// Where the packages are, which the imports of the saved sources depend on.
  final String _packages;

  /// Those of the program that runs. [SourceHashes.next] takes their place once
  /// its compile is accepted.
  SourceHashes sources;

  /// The stamps of the assets that the tests run with.
  String? _assets = '';

  /// Where a read counts, see [FileReads].
  final List<String> roots;

  /// The `flutter_test_config.dart` of each test file.
  final Map<String, String?> configs;

  /// The runs of each test file, each with other sources, reads or selected
  /// tests, the last one first.
  Map<String, List<_Run>> _runs = {};

  void _load() {
    // Also when another hottest deleted or damaged them.
    _runs = {};
    try {
      final json = jsonDecode(_file.readAsStringSync()) as Map<String, dynamic>;
      if (json['version'] != _version) {
        return;
      }
      final runs = {
        for (final MapEntry(:key, :value) in (json['files'] as Map<String, dynamic>).entries)
          key: [for (final run in value as List) _Run.fromJson(run as Map<String, dynamic>)],
      };
      if (json['hottest'] == _hottest && json['packages'] == _packages) {
        sources.restore(json['sources'] as Map<String, dynamic>);
      }
      _runs = runs;
    } on Object {
      // None yet, or one that another version or a full disk left behind.
    }
  }

  /// Reads [paths] again, and what they import for the first time. Before they
  /// compile, so the hashes are never of newer files than the tests ran with.
  void refresh(Iterable<String> paths) => sources.refresh(paths);

  /// Takes the assets as they were bundled last. Not while they are bundled.
  void refreshAssets(Sdk sdk) {
    final fingerprint = bundledFingerprint();
    _assets = sdk.isFlutter && fingerprint.isEmpty ? null : stableHash([fingerprint]);
  }

  /// What [testFile] runs with, without what it reads. Null when that can't be
  /// told.
  String? fingerprintOf(String testFile) {
    final hash = sources.hashOf(_rootsOf(testFile));
    return hash == null || _assets == null ? null : '$_key $_assets $hash';
  }

  List<String> _rootsOf(String testFile) => [
    for (final it in [testFile, ?configs[testFile]]) _absolute('${sources._project.path}/$it'),
  ];

  /// Which of [testFiles] can be left out, as exactly their tests that match
  /// [filter] ran together and passed or were skipped, and why the others run.
  ///
  /// Tests of a file can depend on each other, so a run of more or fewer of them
  /// says nothing.
  UnchangedFiles check(Iterable<String> testFiles, String? filter) {
    final reads = _ReadHashes(roots);
    final matched = <String, _Run>{};
    final Map<String, RunReason> reasons = {};
    int passed = 0;
    int skipped = 0;
    for (final file in testFiles) {
      final runs = _runs[file] ?? const [];
      final fingerprint = runs.isEmpty ? null : fingerprintOf(file);
      final current = runs.where((it) => _isCurrent(it, fingerprint, reads)).toList();
      final RunReason reason;
      if (current.isEmpty) {
        reason = runs.isEmpty ? RunReason.isNew : RunReason.changed;
      } else {
        final selected = current.first.tests.where((name) => matchesName(name, filter)).toSet();
        final run = selected.isEmpty ? current.first : current.where((it) => it.isOf(selected)).firstOrNull;
        if (run != null && !selected.any(run.failed.contains)) {
          matched[file] = run;
          final skippedHere = selected.where(run.skipped.contains).length;
          passed += selected.length - skippedHere;
          skipped += skippedHere;
          continue;
        }
        if (current.any((it) => selected.any(it.failed.contains))) {
          reason = RunReason.failed;
        } else {
          reason = runs.any((it) => it.isOf(selected)) ? RunReason.changed : RunReason.isNew;
        }
      }
      reasons[file] = reason;
    }
    return UnchangedFiles._(matched, reasons, passed, skipped);
  }

  /// Whether [testFile] ever loaded, also with other sources.
  bool hasLoaded(String testFile) => _runs[testFile]?.isNotEmpty ?? false;

  /// Keeps the results of a run that started at [runStart], where the tests
  /// were declared from [declareStart] on: the [results] of the tests [names],
  /// by their index. A flaky one counts as failed, it runs again. Nothing is
  /// kept of the [uncertain] files, which did not load or failed as a whole.
  void record({
    required List<String> names,
    required Map<int, TestResult> results,
    required Set<String> uncertain,
    required FileReads reads,
    required DateTime runStart,
    required DateTime declareStart,
  }) {
    if (_assets == null || !sources.isSettled) {
      // The tests ran with other sources than the hashes tell.
      return;
    }
    final Map<String, TestOutcome> outcomes = {
      for (final MapEntry(:key, :value) in results.entries) names[key]: value.outcome,
    };
    final Set<String> seen = <String>{};
    final _ReadHashes now = _ReadHashes(roots, notAfter: runStart.subtract(fileTimeLag));
    final RandomAccessFile? lock = _lock();
    try {
      final Map<String, Set<String>> declared = {};
      for (final String name in names) {
        (declared[splitTestName(name).$1] ??= <String>{}).add(name);
      }
      _record(
        declared: declared,
        results: outcomes,
        uncertain: {
          ...uncertain,
          // Of two tests with the same name, only one result would count.
          for (final String name in names)
            if (!seen.add(name)) splitTestName(name).$1,
        },
        reads: reads,
        now: now,
        nowDeclared: declareStart == runStart ? now : _ReadHashes(roots, notAfter: declareStart.subtract(fileTimeLag)),
      );
    } finally {
      lock?.closeSync();
    }
  }

  void _record({
    required Map<String, Set<String>> declared,
    required Map<String, TestOutcome> results,
    required Set<String> uncertain,
    required FileReads reads,
    required _ReadHashes now,
    required _ReadHashes nowDeclared,
  }) {
    final before = _ReadHashes(roots, known: now);
    // Only looked at when a test starts a program.
    late final haveProgramsChanged = sources.haveProgramsChanged();
    // Another hottest can have saved other files meanwhile.
    _load();
    // Whatever was known of the files as they are now no longer holds.
    void forget(String file) => _runs[file]?.removeWhere((it) => it.fingerprint == fingerprintOf(file));
    for (final file in uncertain) {
      forget(file);
    }
    files:
    for (final MapEntry(key: file, value: tests) in declared.entries) {
      final ran = tests.where(results.containsKey).toSet();
      // One that ran no test only declared them in an isolate with other files,
      // where another one can have read what they share. A file that nobody
      // asked for has a space in its path or is of another hottest.
      if (ran.isEmpty || uncertain.contains(file) || !configs.containsKey(file)) {
        continue;
      }
      final fingerprint = fingerprintOf(file);
      if (fingerprint == null || (this.sources.startsProgram(_rootsOf(file)) && haveProgramsChanged)) {
        // The program compiled its sources later than the tests.
        forget(file);
        continue;
      }
      final List<_Run> runs = _runs[file] ??= [];
      final sources = {file, ?configs[file]};
      if (reads.isUnknown(sources)) {
        forget(file);
        continue;
      }
      final hashed = <_Read>{};
      for (final (:kind, :path, :source, :isDeclaring) in reads.readsOf(sources)) {
        final hash = (isDeclaring ? nowDeclared : now).of(kind, path);
        if (hash == null) {
          // Changed since the run started, by the test or after it read it.
          forget(file);
          continue files;
        }
        hashed.add((kind: kind, path: path, source: source, isDeclaring: isDeclaring, hash: hash));
      }
      final passed = <String>{};
      final skipped = <String>{};
      final failed = <String>{};
      for (final name in ran) {
        switch (results[name]!) {
          case TestOutcome.passed:
            passed.add(name);
          case TestOutcome.skipped:
            skipped.add(name);
          case TestOutcome.failed:
          case TestOutcome.flaky:
            failed.add(name);
        }
      }
      final Iterable<_Run> others = runs.where((it) {
        if (!_isCurrent(it, fingerprint, before)) {
          return it.failed.isEmpty;
        }
        // A test that failed now runs again, also where it passed or was skipped before.
        return !it.isOf(ran) && !it.ran.any(failed.contains);
      });
      _runs[file] = [
        _Run(fingerprint: fingerprint, tests: tests, passed: passed, skipped: skipped, failed: failed, reads: hashed),
        ...others.take(_maxRuns - 1),
      ];
    }
    _save();
  }

  /// Keeps another hottest from saving until it is closed. Null where files
  /// can't be locked.
  RandomAccessFile? _lock() {
    RandomAccessFile? file;
    try {
      _file.parent.createSync(recursive: true);
      return (file = File('${_file.path}.lock').openSync(mode: FileMode.append))..lockSync(FileLock.blockingExclusive);
    } on FileSystemException {
      file?.closeSync();
      return null;
    }
  }

  void _save() {
    final json = jsonEncode({
      'version': _version,
      'hottest': _hottest,
      'packages': _packages,
      'files': _runs,
      'sources': sources,
    });
    final temporary = File('${_file.path}.$pid');
    try {
      // Never half of one, for a hottest that reads it now.
      temporary
        ..writeAsStringSync(json)
        ..renameSync(_file.path);
    } on FileSystemException catch (error) {
      // Without the file all tests run next time. The one from before can call
      // a test passed that failed now.
      for (final file in [temporary, _file]) {
        try {
          file.deleteSync();
        } on FileSystemException {
          // Not there, or as locked as before.
        }
      }
      if (_file.existsSync()) {
        stderr.writeln('Could not save the results for --skip-unchanged, run once without it: $error');
      }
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

/// The matching runs and why the other files need to run.
class UnchangedFiles {
  const UnchangedFiles() : this._(const {}, const {}, 0, 0);
  const UnchangedFiles._(this._runs, this._fileReasons, this.passed, this.skipped);

  final Map<String, _Run> _runs;
  final Map<String, RunReason> _fileReasons;
  final int passed;
  final int skipped;

  Map<RunReason, int> get reasons => _countReasons(_fileReasons.values);

  static Map<RunReason, int> _countReasons(Iterable<RunReason> values) {
    final Map<RunReason, int> counts = {};
    for (final RunReason reason in values) {
      counts.update(reason, (int it) => it + 1, ifAbsent: () => 1);
    }
    return counts;
  }

  Iterable<String> get files => _runs.keys;

  Map<String, TestOutcome> get outcomes => {
    for (final run in _runs.values) ...{
      for (final name in run.passed) name: TestOutcome.passed,
      for (final name in run.skipped) name: TestOutcome.skipped,
    },
  };

  void restoreReads(FileReads into) {
    for (final run in _runs.values) {
      for (final read in run.reads) {
        into.restore(read.kind, read.path, source: read.source, isDeclaring: read.isDeclaring);
      }
    }
  }

  /// `skipped 27 unchanged test files with 180 passed tests`.
  String describeSkipped() {
    final results = [
      if (passed > 0 || skipped == 0) _count(passed, 'passed test'),
      if (skipped > 0) _count(skipped, 'skipped test'),
    ];
    return 'skipped ${_count(files.length, 'unchanged test file')} with ${results.join(' and ')}';
  }

  /// `running 30 test files: 28 changed, 2 failed before`.
  String describeRunning({Set<String>? only}) {
    final Map<RunReason, int> counts = only == null
        ? reasons
        : _countReasons([
            for (final MapEntry(key: String file, value: RunReason reason) in _fileReasons.entries)
              if (only.contains(file)) reason,
          ]);
    final parts = [
      for (final reason in RunReason.values)
        if (counts.containsKey(reason)) '${counts[reason]} ${reason.label}',
    ];
    return 'running ${_count(counts.values.fold(0, (sum, it) => sum + it), 'test file')}: ${parts.join(', ')}';
  }
}

/// The libraries that the build hooks built, see `buildNativeAssets`.
List<String> _nativeLibraries() {
  final file = nativeAssetsFile;
  if (file == null) {
    return const [];
  }
  final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  return [
    for (final assets in (json['native-assets'] as Map<String, dynamic>).values)
      for (final asset in (assets as Map<String, dynamic>).values)
        if (asset is List && asset.length == 2 && asset.first == 'absolute' && asset.last is String)
          asset.last as String,
  ];
}

String _absolute(String path) => File(path).absolute.uri.toFilePath();

/// What identifies the SDK version in the run key.
List<String> sdkKey(Sdk sdk) {
  final String? root = sdk.flutterRoot;
  return [
    fileStamp(File(sdk.dart)),
    // A new Flutter can come with the same Dart.
    if (root != null)
      for (final String file in ['version', 'bin/cache/flutter.version.json'])
        '${digestOfFile(realPath('$root/$file'))}',
  ];
}

/// The `lib/` of the packages that can change, by the `lib/` of each pinned
/// package that depends on them, as with a path in `dependency_overrides`.
/// Empty in most projects.
///
/// A pinned package that is not in [graph], the `package_graph.json` of pub, or
/// there with another version, as an older pub does not write that file, can
/// depend on all of them, but for the [project] itself, which would leave
/// nothing to skip.
Map<String, List<String>> unpinnedBelow(
  PackageConfig packages,
  File graph,
  bool Function(String path) isPinned, {
  required Directory project,
}) {
  final dependencies = <String, List<String>>{};
  final directories = {
    for (final package in packages.packages)
      if (isPinned(package.lib)) package.name: baseName(package.root),
  };
  try {
    final json = jsonDecode(graph.readAsStringSync()) as Map<String, dynamic>;
    for (final package in (json['packages'] as List).cast<Map<String, dynamic>>()) {
      final name = package['name'] as String;
      // In the pub cache, like `path-1.9.0`. The time of the graph tells nothing,
      // pub leaves it alone when only the package config needs a new one.
      final directory = directories[name] ?? '';
      if (directory.startsWith('$name-') && directory != '$name-${package['version']}') {
        continue;
      }
      // Not the dev dependencies, only the tests of the package need them.
      dependencies[name] = List.from(package['dependencies'] as List);
    }
  } on Object {
    // Without the graph, or with half of one, none is known.
    dependencies.clear();
  }
  final dependents = <String, List<String>>{};
  for (final MapEntry(key: name, value: some) in dependencies.entries) {
    for (final dependency in some) {
      (dependents[dependency] ??= []).add(name);
    }
  }
  final pinned = {
    for (final package in packages.packages)
      if (isPinned(package.lib)) package.name: package.lib,
  };
  final unknown = pinned.keys.where((it) => !dependencies.containsKey(it)).toList();
  final below = <String, List<String>>{};
  for (final package in packages.packages) {
    if (pinned.containsKey(package.name)) {
      continue;
    }
    final above = {package.name, if (package.root != withoutSlash(project.path)) ...unknown};
    final open = [...above];
    while (open.isNotEmpty) {
      open.addAll((dependents[open.removeLast()] ?? const []).where(above.add));
    }
    for (final name in above) {
      final lib = pinned[name];
      if (lib != null) {
        (below[lib] ??= []).add(package.lib);
      }
    }
  }
  return below;
}

/// The project and its path dependencies, where the files that tests read
/// count, also by their paths without symlinks.
List<String> _readRoots(PackageConfig packages, bool Function(String path) isPinned) => {
  for (final String root in [
    Directory.current.path,
    for (final package in packages.packages)
      if (!isPinned(withSeparator(package.root))) package.root,
  ]) ...[root, realPath(root)],
}.toList();

typedef _Read = ({ReadKind kind, String path, String source, bool isDeclaring, String hash});

class _Run {
  _Run({
    required this.fingerprint,
    required this.tests,
    required this.passed,
    required this.skipped,
    required this.failed,
    required this.reads,
  });

  factory _Run.fromJson(Map<String, dynamic> json) => _Run(
    fingerprint: json['fingerprint'] as String,
    tests: (json['tests'] as List).cast<String>().toSet(),
    passed: (json['passed'] as List).cast<String>().toSet(),
    skipped: (json['skipped'] as List).cast<String>().toSet(),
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
  final Set<String> skipped;
  final Set<String> failed;
  final Set<_Read> reads;

  Set<String> get ran => {...passed, ...skipped, ...failed};

  /// Whether exactly the tests [names] ran.
  bool isOf(Set<String> names) => ran.length == names.length && ran.containsAll(names);

  Map<String, Object> toJson() => {
    'fingerprint': fingerprint,
    'tests': [...tests],
    'passed': [...passed],
    'skipped': [...skipped],
    'failed': [...failed],
    'reads': [
      for (final it in reads) [it.kind.name, it.path, it.source, it.isDeclaring, it.hash],
    ],
  };
}

/// What tools write all the time in any directory. A test that lists it, or
/// starts a program, does not mean them.
const _toolFiles = {'.dart_tool', '.git', '.idea', '.DS_Store'};

/// The state of what tests read, each looked at once.
class _ReadHashes {
  _ReadHashes(this._roots, {this.notAfter, this.known});

  final List<String> _roots;

  /// What changed from then on has no hash, nobody knows which state the test
  /// saw.
  final DateTime? notAfter;

  /// Looked at files right now too, so what it has a hash of needs no second look.
  final _ReadHashes? known;
  final _hashes = <(ReadKind, String), String?>{};

  String? of(ReadKind kind, String path) => _hashes.putIfAbsent((kind, path), () {
    final hash = known?._hashes[(kind, path)];
    if (hash != null) {
      return hash;
    }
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

  /// A file that was moved here keeps when it was modified.
  ///
  /// shortcut: not noticed when a whole directory is swapped for an older one
  /// during the run, or a single file on Windows, which keeps both times. Check
  /// the directories above when that matters.
  bool _isTooNew(FileStat stat) =>
      notAfter != null && !(stat.modified.isBefore(notAfter!) && stat.changed.isBefore(notAfter!));

  /// Whether a symlink in [path] can lead elsewhere since [notAfter], which the
  /// time of its directory tells.
  bool _hasNewLink(String path) => notAfter != null && linksTo(path).any((it) => _isTooNew(File(it).parent.statSync()));

  String? _file(String path) {
    final real = realPath(path);
    if (real != path && _hasNewLink(path)) {
      return null;
    }
    final state = _stateOf(real);
    // A symlink can lead somewhere else, where it looks the same.
    return state == null || real == path ? state : '$state $real';
  }

  String? _stateOf(String real) {
    final stat = File(real).statSync();
    if (stat.type == FileSystemEntityType.notFound) {
      // Deleted just now, which the time of the closest directory tells.
      Directory parent = File(real).parent;
      while (!parent.existsSync() && parent.path != parent.parent.path) {
        parent = parent.parent;
      }
      return _isTooNew(parent.statSync()) ? null : 'missing';
    }
    if (_isTooNew(stat)) {
      return null;
    }
    if (stat.type == FileSystemEntityType.directory) {
      return 'directory:${stat.mode}';
    }
    final digest = digestOfFile(real);
    // Too large to read, or no regular file.
    final content = digest == null ? fileStamp(File(real)) : '${digest.length}:${digest.hash}';
    return '$content:${stat.mode}';
  }

  /// The names of the files and what is in them, as a test can read a file that
  /// it got from a list without a read of its own. Null when that includes
  /// something outside the project, which can be any number of files.
  String? _entries(String path, {required bool isRecursive}) {
    final directory = Directory(path);
    if (!directory.existsSync()) {
      return _file(path);
    }
    bool isElsewhere(String real) => !_isIn(_roots, real);
    final realDirectory = realPath(path);
    if (isElsewhere(realDirectory) || realDirectory != path && _hasNewLink(path)) {
      return null;
    }
    final entries = <String>[];
    final open = [directory];
    // Symlinks can lead to a directory above.
    final visited = {realDirectory};
    while (open.isNotEmpty) {
      final it = open.removeLast();
      if (_isTooNew(it.statSync())) {
        return null;
      }
      for (final entity in it.listSync(followLinks: false)) {
        if (_toolFiles.contains(baseName(entity.path)) || !isReadInScope(entity.path, _roots)) {
          continue;
        }
        final isDirectory = FileSystemEntity.isDirectorySync(entity.path);
        final real = realPath(entity.path);
        if (real != entity.path && _hasNewLink(entity.path)) {
          return null;
        }
        if (isElsewhere(real)) {
          return null;
        }
        if (!isReadInScope(real, _roots)) {
          // An output, through a symlink.
          continue;
        }
        final state = isDirectory ? '$real/' : of(ReadKind.path, entity.path);
        if (state == null) {
          return null;
        }
        entries.add('${entity.path} $state');
        if (isDirectory && isRecursive && visited.add(real)) {
          open.add(Directory(entity.path));
        }
      }
    }
    return stableHash(entries..sort());
  }
}

/// A Dart file: when it was read, the hash of its path and content, what it
/// imports, which test files it names, whether it starts another program, and
/// whether what it needs can't be told, as when it starts an isolate.
class _Source {
  _Source({
    required this.stamp,
    required this.hash,
    this.imports = const [],
    this.namedTests = const [],
    this.startsProgram = false,
    this.isUnknown = false,
    this.isRecent = false,
  });

  final String stamp;
  final int hash;

  /// Whether it changed right before it was read. Another change then can leave
  /// it with the same stamp.
  final bool isRecent;
  final List<String> imports;
  final List<String> namedTests;
  final bool startsProgram;
  final bool isUnknown;
}

/// The sources of the project and its path dependencies, to tell for a test
/// file whether anything it imports changed.
///
/// The imports come from a search in the text, which finds too much rather
/// than too little. A conditional import counts with all its files.
class SourceHashes {
  SourceHashes(this._packages, this.isPinned, {Directory? project, this._below = const {}})
    : _project = project ?? Directory.current;

  final Directory _project;

  final PackageConfig _packages;

  /// See [pinnedPaths].
  final bool Function(String path) isPinned;

  /// See [unpinnedBelow]. An import of such a package counts as one of its
  /// `lib/`, which in turn imports all that is below it.
  final Map<String, List<String>> _below;
  final _sources = <String, _Source>{};

  /// Those read before, right as long as the file has the same stamp.
  final _saved = <String, _Source>{};

  /// The hash of all Dart files of the project, once one starts a program. Null
  /// when some can't be found.
  int? _programs = 0;

  /// The project and its path dependencies.
  late final Set<String> _roots = {
    realPath(_project.path),
    for (final package in _packages.packages)
      if (!isPinned(package.lib)) realPath(package.root),
  };

  /// The files that [_programs] is of.
  Set<String> _programFiles = const {};

  /// Those that the program can have in another state than the hashes tell.
  final _outdated = <String>{};

  /// Those to compile again, else no result can be saved after it. Also those
  /// that changed since without an event, which [settle] would find.
  Set<String> get outdated => {..._outdated, ...changed()};

  /// Call it once after each compile, which can have read any source later than
  /// this: a recompile also reads what imports a change, and its parts.
  void settle() => _outdated.addAll(changed());

  /// Whether the hashes are of the sources that were compiled.
  bool get isSettled => _outdated.isEmpty;

  /// All or nothing, when [json] is not what [toJson] wrote.
  void restore(Map<String, dynamic> json) {
    final restored = <String, _Source>{};
    for (final MapEntry(key: path, :value) in json.entries) {
      final [stamp, hash, startsProgram, isUnknown, namedTests, ...imports] = value as List<dynamic>;
      restored[path] = _Source(
        stamp: stamp as String,
        hash: int.parse(hash as String),
        startsProgram: startsProgram as bool,
        isUnknown: isUnknown as bool,
        imports: List.from(imports),
        namedTests: List.from(namedTests as List),
      );
    }
    _saved.addAll(restored);
  }

  Map<String, Object> toJson() => {
    for (final MapEntry(key: path, value: it) in {..._saved, ..._sources}.entries)
      if (!it.isRecent) path: [it.stamp, '${it.hash}', it.startsProgram, it.isUnknown, it.namedTests, ...it.imports],
  };

  /// The hashes once a compile of the changed [paths] is accepted, where the
  /// program before has the sources [compiled].
  ///
  /// Not these themselves, as the program keeps its sources when the compile
  /// fails. What it does not have is read again too, it can have changed
  /// without an event, like a draft whose directory was renamed.
  SourceHashes next(Iterable<String> paths, {required Set<String> compiled}) {
    final next = SourceHashes(_packages, isPinned, project: _project, below: _below);
    next._sources.addAll(_sources);
    next._outdated.addAll(_outdated);
    next._saved.addAll(_saved);
    // The compiler reads them again, whatever their stamp says.
    for (final path in paths) {
      next._saved.remove(path);
    }
    return next..refresh({...paths, ..._sources.keys.where((it) => !compiled.contains(it))});
  }

  /// Reads [paths] again, and what they import for the first time.
  void refresh(Iterable<String> paths) {
    for (final path in paths) {
      _sources.remove(path);
    }
    _readAll(paths);
    if (_sources.values.any((it) => it.startsProgram)) {
      final Set<String>? all = _programSources();
      _programFiles = all ?? const {};
      _readAll(all ?? const []);
      _namedBy.clear();
      for (final MapEntry(key: path, value: source) in _sources.entries) {
        for (final name in source.namedTests) {
          (_namedBy[name] ??= {}).add(path);
        }
      }
      if (all == null) {
        _programs = null;
      } else {
        final sources = _reachableFrom(all.where(usedByProgram).toList());
        _programs = sources.fold<int>(0, (sum, it) => sum + it.hash);
      }
    }
  }

  final _namedBy = <String, Set<String>>{};

  /// A test file can be part of another program when another source names it.
  bool usedByProgram(String path) =>
      !path.endsWith('_test.dart') || (_namedBy[baseName(path)]?.any((it) => it != path) ?? false);

  void _readAll(Iterable<String> paths) {
    final open = [...paths];
    while (open.isNotEmpty) {
      final path = open.removeLast();
      if (!_sources.containsKey(path)) {
        _outdated.remove(path);
        open.addAll((_sources[path] = _read(path)).imports);
      }
    }
  }

  /// Whether [path] is still as it was read, and compiled.
  bool isAsRead(String path) => !_outdated.contains(path) && _sources[path]?.stamp == fileStamp(File(path));

  /// The files that changed since they were read.
  Set<String> changed() => {
    for (final MapEntry(key: path, value: it) in _sources.entries)
      if (fileStamp(File(path)) != it.stamp) path,
  };

  /// Whether a program that starts now can have other sources than the hashes
  /// tell. A new file has no stamp yet, and nobody may watch its directory.
  bool haveProgramsChanged() {
    final Set<String>? all = _programSources();
    return all == null || all.length != _programFiles.length || !_programFiles.containsAll(all) || changed().isNotEmpty;
  }

  /// The Dart files a started program can begin at: everything in the project,
  /// and `bin/` of every unpinned package (which `dart run pkg:exe` can start).
  Set<String>? _programSources() {
    final Set<String>? all = _dartFiles(_project);
    if (all == null) {
      return null;
    }
    final String projectRoot = realPath(_project.path);
    for (final package in _packages.packages) {
      if (isPinned(package.lib) || realPath(package.root) == projectRoot) {
        continue;
      }
      final String binPath = '${package.root}${Platform.pathSeparator}bin';
      final FileSystemEntityType type = FileSystemEntity.typeSync(binPath, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        continue;
      }
      String scanPath = binPath;
      if (type == FileSystemEntityType.link) {
        if (!FileSystemEntity.isDirectorySync(binPath)) {
          continue;
        }
        final String real = realPath(binPath);
        if (_isSkipped(real, isDirectory: true)) {
          continue;
        }
        if (!_isIn(_roots, real)) {
          return null;
        }
        all.add('$binPath -> $real');
        scanPath = real;
      } else if (type != FileSystemEntityType.directory) {
        continue;
      }
      final Set<String>? binFiles = _dartFiles(Directory(scanPath));
      if (binFiles == null) {
        return null;
      }
      all.addAll(binFiles);
    }
    return all;
  }

  /// The Dart files below [root], another program can need each. Null when a
  /// directory can't be read or a symlink leads out of the project, what is in
  /// there can change unnoticed.
  ///
  /// A symlink is in there with where it leads, as a file that does not exist, to
  /// notice when it leads elsewhere.
  Set<String>? _dartFiles(Directory root) {
    final files = <String>{};
    final open = [root.path];
    // Symlinks can lead to a directory above.
    final visited = {realPath(root.path)};
    while (open.isNotEmpty) {
      final List<FileSystemEntity> entities;
      try {
        entities = Directory(open.removeLast()).listSync(followLinks: false);
      } on FileSystemException {
        return null;
      }
      // Only next to it, build/ is the output of a package.
      final isPackage = entities.any((it) => baseName(it.path) == 'pubspec.yaml');
      for (final entity in entities) {
        final name = baseName(entity.path);
        if (_toolFiles.contains(name) || (isPackage && name == 'build')) {
          continue;
        }
        String path = entity.path;
        bool isDirectory = entity is Directory;
        if (entity is Link) {
          isDirectory = FileSystemEntity.isDirectorySync(path);
          if (!isDirectory && !name.endsWith('.dart')) {
            continue;
          }
          path = realPath(path);
          if (_isSkipped(path, isDirectory: isDirectory)) {
            continue;
          }
          if (!_isIn(_roots, path)) {
            return null;
          }
          files.add('${entity.path} -> $path');
        } else if (_isSkipped(path, isDirectory: isDirectory)) {
          continue;
        }
        if (isDirectory) {
          if (visited.add(path)) {
            open.add(path);
          }
        } else if (name.endsWith('.dart')) {
          files.add(path);
        }
      }
    }
    return files;
  }

  /// Whether [path] stays out of the fallback scan for started programs: pinned
  /// packages, Flutter or Dart SDKs, and linked git worktrees that hold neither
  /// the project nor a path dependency.
  bool _isSkipped(String path, {required bool isDirectory}) {
    if (isPinned(isDirectory ? withSeparator(path) : path)) {
      return true;
    }
    if (!isDirectory) {
      return false;
    }
    if (_isSdk(path)) {
      return true;
    }
    return _isLinkedWorktree(path) && !_roots.any((String root) => _isIn([realPath(path)], root));
  }

  _Source _read(String path) {
    final stamp = fileStamp(File(path));
    final libs = _below[path];
    if (libs != null) {
      final files = [
        for (final lib in libs)
          if (Directory(lib).existsSync()) _dartFiles(Directory(lib)),
      ];
      return _Source(
        stamp: stamp,
        hash: 0,
        imports: [for (final it in files) ...?it],
        // Nobody can tell what changes in a directory that can't be read.
        isUnknown: files.contains(null),
        // Never saved, a new file does not change the stamp.
        isRecent: true,
      );
    }
    final saved = _saved[path];
    if (saved != null && saved.stamp == stamp) {
      return saved;
    }
    final isRecent = !File(path).statSync().modified.isBefore(DateTime.now().subtract(fileTimeLag));
    final Uint8List bytes;
    try {
      bytes = File(path).readAsBytesSync();
    } on FileSystemException {
      return _Source(stamp: stamp, hash: _hash(utf8.encode('$path missing')));
    }
    final text = utf8.decode(bytes, allowMalformed: true);
    final source = _Source(
      stamp: stamp,
      hash: _hash(bytes, _hash(utf8.encode(path))),
      imports: _importsOf(path, text),
      namedTests: namedTestsIn(text),
      startsProgram: startsDartProgram(text),
      isUnknown: _hidesReads.hasMatch(text),
      isRecent: isRecent,
    );
    if (!isRecent) {
      _saved[path] = source;
    }
    return source;
  }

  static final _directiveStart = RegExp(r'\b(?:import|export|part)\b');
  static final _directiveEnd = RegExp(r';|//|/\*');

  /// A semicolon in a comment can come before a conditional import.
  static int _endOfDirective(String source, int start) {
    int offset = start;
    while (true) {
      final match = _directiveEnd.allMatches(source, offset).firstOrNull;
      if (match == null || match[0] == ';') {
        return match?.end ?? source.length;
      }
      final end = match[0] == '//' ? '\n' : '*/';
      final at = source.indexOf(end, match.end);
      if (at < 0) {
        return source.length;
      }
      offset = at + end.length;
    }
  }

  static final RegExp _escapedChar = RegExp(r'\\(.)');

  /// Check every pair of consecutive quotes of each kind. An apostrophe in a
  /// comment or the other quote inside a string must not hide an import.
  /// Neither scan backtracks over generated files.
  static Iterable<String> _importUris(String source) sync* {
    const String suffix = '.dart';
    if (!source.contains(suffix)) {
      return;
    }
    const int newline = 0x0A;
    const int singleQuote = 0x27;
    const int doubleQuote = 0x22;
    const int backslash = 0x5C;
    int offset = 0;
    while (offset < source.length) {
      final RegExpMatch? start = _directiveStart.allMatches(source, offset).firstOrNull;
      if (start == null) {
        return;
      }
      offset = _endOfDirective(source, start.end);
      int lastSingle = -1;
      int lastDouble = -1;
      for (int i = start.end; i < offset; i++) {
        final int c = source.codeUnitAt(i);
        if (c == newline) {
          lastSingle = -1;
          lastDouble = -1;
        } else if (c == backslash) {
          // Skip escaped quotes like `\'` inside a string, but not a newline.
          if (i + 1 < offset && source.codeUnitAt(i + 1) != newline) {
            i++;
          }
        } else if (c == singleQuote || c == doubleQuote) {
          final int previous = c == singleQuote ? lastSingle : lastDouble;
          final int at = i - suffix.length;
          if (previous >= 0 && previous < at && source.startsWith(suffix, at)) {
            final String raw = source.substring(previous + 1, i);
            yield raw.contains(r'\') ? raw.replaceAllMapped(_escapedChar, (Match it) => it[1]!) : raw;
          }
          if (c == singleQuote) {
            lastSingle = i;
          } else {
            lastDouble = i;
          }
        }
      }
    }
  }

  List<String> _importsOf(String path, String source) {
    final base = File(path).uri;
    final imports = <String>{};
    for (final uri in _importUris(source)) {
      final imported = _pathOf(base, uri);
      if (imported != null) {
        imports.addAll(isPinned(imported) ? _below.keys.where(imported.startsWith) : [imported]);
      }
    }
    return imports.toList();
  }

  /// Null for what no file can have as its path, like some text in quotes.
  String? _pathOf(Uri base, String import) {
    try {
      final uri = base.resolve(import);
      // A look at another host can take a minute on Windows.
      final isElsewhere = uri.isScheme('file') && uri.host != base.host;
      return isElsewhere ? null : _packages.pathOf(uri);
    } on Object {
      // Uri throws exceptions and errors, like for %FF or for a character that
      // Windows does not take.
      return null;
    }
  }

  /// A hash of [roots] and everything they import, in any order. Null when they
  /// start a program and it can't be told what that needs.
  String? hashOf(List<String> roots) {
    final sources = _reachableFrom(roots);
    // Their reads bypass the worker's IOOverrides.
    if (sources.any((it) => it.isUnknown)) {
      return null;
    }
    final sum = sources.fold(0, (sum, it) => sum + it.hash);
    if (!sources.any((it) => it.startsProgram)) {
      return '$sum';
    }
    return _programs == null ? null : '$sum $_programs';
  }

  /// Whether one of [roots] or anything they import starts another program.
  bool startsProgram(List<String> roots) => _reachableFrom(roots).any((it) => it.startsProgram);

  List<_Source> _reachableFrom(List<String> roots) {
    final visited = {...roots};
    final open = [...roots];
    final sources = <_Source>[];
    while (open.isNotEmpty) {
      final source = _sources[open.removeLast()];
      if (source != null) {
        sources.add(source);
        open.addAll(source.imports.where(visited.add));
      }
    }
    return sources;
  }
}

bool _isCurrent(_Run run, String? fingerprint, _ReadHashes reads) =>
    run.fingerprint == fingerprint && run.reads.every((it) => reads.of(it.kind, it.path) == it.hash);

String _count(int count, String what) => '$count $what${count == 1 ? '' : 's'}';

int _hash(List<int> bytes, [int seed = 0x14650fb0739d0383]) {
  int hash = seed;
  for (int i = 0; i < bytes.length; i++) {
    hash = (hash ^ bytes[i]) * 0x100000001b3;
  }
  // Sums of these should differ in all bits.
  hash = (hash ^ (hash >>> 32)) * 0x4cf5ad432745937f;
  return hash ^ (hash >>> 29);
}

/// Whether [path] is one of [roots] or below it.
bool _isIn(Iterable<String> roots, String path) => roots.any((it) => path == it || path.startsWith(withSeparator(it)));

/// A new isolate and the `fromRawPath` constructors bypass our [IOOverrides].
/// Those of a test replace them, and can change the working directory unnoticed.
final RegExp _hidesReads = RegExp(r'\bIsolate\s*\.\s*run\b|\bcompute\s*[<(]|\bfromRawPath\b|\bIOOverrides\b');

final RegExp _testName = RegExp(r'(?<![\w.-])[\w.-]+_test\.dart\b');

/// Test file names mentioned in [text], like `foo_test.dart`.
List<String> namedTestsIn(String text) {
  if (!text.contains('_test.dart')) {
    return const [];
  }
  return {for (final RegExpMatch match in _testName.allMatches(text)) match[0]!}.toList();
}

bool _isSdk(String directory) => File('$directory/bin/flutter').existsSync() || isDartSdk(directory);

final RegExp _worktreeGitDir = RegExp(r'(?:^|[/\\])worktrees[/\\][^/\\]+[/\\]?$');
final RegExp _moduleGitDir = RegExp(r'(?:^|[/\\])modules[/\\]');

/// Whether [directory] is a linked git worktree, whose `.git` file points into
/// a `worktrees/` directory. Submodules point into `modules/` instead.
bool _isLinkedWorktree(String directory) {
  final File git = File('$directory/.git');
  if (git.statSync().type != FileSystemEntityType.file) {
    return false;
  }
  try {
    final String content = git.readAsStringSync().trim();
    if (!content.startsWith('gitdir:')) {
      return false;
    }
    final String target = content.substring('gitdir:'.length).trim();
    return _worktreeGitDir.hasMatch(target) && !_moduleGitDir.hasMatch(target);
  } on FileSystemException {
    return false;
  }
}
