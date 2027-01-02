import 'dart:convert';
import 'dart:io';

import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/compile/fingerprint.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/embedded_sources.dart';
import 'package:hottest/src/package_kernels.dart';
import 'package:hottest/src/project/build_hooks.dart';
import 'package:hottest/src/project/file_comments.dart';
import 'package:hottest/src/project/package_config.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';
import 'package:hottest/src/project/test_assets.dart';
import 'package:hottest/src/project/test_files.dart';
import 'package:hottest/src/reads.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/import_graph.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/watch_rerun.dart';
import 'package:hottest/src/test_report.dart';

/// A source and its stamp when it was compiled.
typedef _Source = (String path, String stamp);

/// Take passes off disk before attempting their files. An interrupted run
/// must leave no pass behind, even if it never reported a failure.
abstract class _PassStore {
  final _ticket = '$pid-${DateTime.now().microsecondsSinceEpoch}';
  final _passes = <String, _Pass>{};
  static final _version = stableHash(['11', hottestVersion, ...embeddedSources.values]);

  void _reserve(void Function() select) {
    _locked(() {
      try {
        final data = jsonDecode(_file.readAsStringSync()) as Map;
        if (data['version'] == _version) {
          final sources = [
            for (final [path as String, stamp as String] in (data['sources'] as List).cast<List>()) (path, stamp),
          ];
          for (final MapEntry(:key, :value) in (data['files'] as Map).entries) {
            _passes[key as String] = _Pass.fromJson(value as Map, sources);
          }
        }
      } on Object {
        _passes.clear();
      }
      select();
      _write();
    });
  }

  /// A file can run under another name than its pass has, through a symlink or
  /// in another case, and fail. Only the pass under the same name comes back.
  void _removeOtherNames(List<String> files) {
    if (_passes.isNotEmpty) {
      final selected = files.map(realPath).toSet();
      _passes.removeWhere((file, _) => selected.contains(realPath(file)));
    }
  }

  void _commit() {
    _locked(() {
      try {
        final data = jsonDecode(_file.readAsStringSync()) as Map;
        // A newer invocation owns the file, including its invalidations.
        if (data['ticket'] != _ticket) {
          return;
        }
      } on Object {
        return;
      }
      _write();
    });
  }

  /// Most files share most of their sources, so the passes refer to one list.
  /// A source that changed between two passes is in there once per stamp.
  void _write() {
    final indices = <_Source, int>{};
    final files = {for (final MapEntry(:key, :value) in _passes.entries) key: value.toJson(indices)};
    final sources = [
      for (final (path, stamp) in indices.keys) [path, stamp],
    ];
    final temporary = File('${_file.path}.$pid');
    temporary
      ..writeAsStringSync(jsonEncode({'version': _version, 'ticket': _ticket, 'sources': sources, 'files': files}))
      ..renameSync(_file.path);
  }
}

/// A plain run can disprove a saved pass, but cannot record a new one.
class PlainRun extends _PassStore {
  PlainRun._();

  final _previous = <String, _Pass>{};

  static PlainRun? begin(List<String> files) {
    if (!_file.existsSync()) {
      return null;
    }
    final run = PlainRun._();
    run._reserve(() {
      for (final file in files) {
        final pass = run._passes.remove(file);
        if (pass != null) {
          run._previous[file] = pass;
        }
      }
      run._removeOtherNames(files);
    });
    return run._previous.isEmpty ? null : run;
  }

  void finish({
    required List<Declaration> declarations,
    required List<int> selected,
    required Map<int, TestResult> results,
    required Set<String> uncertain,
  }) {
    for (final i in selected) {
      final outcome = results[i]?.outcome;
      if (outcome != TestOutcome.passed && outcome != TestOutcome.skipped) {
        _previous.remove(declarations[i].file);
      }
    }
    for (final file in uncertain) {
      _previous.remove(file);
    }
    if (_previous.isNotEmpty) {
      _passes.addAll(_previous);
      _commit();
    }
  }
}

/// One complete pass per file recorded with --skip-unchanged.
class SavedResults extends _PassStore {
  SavedResults(this.sdk, this.options, this.packages, this.filter)
    : isPinned = pinnedPaths(sdk, pubCache: packages.pubCache),
      _key = _runKey(sdk, options, filter);

  final Sdk sdk;
  final Options options;
  final PackageConfig packages;
  final String? filter;
  final bool Function(String) isPinned;
  final String? _key;
  final _compiled = <String, String>{};
  final _starters = <String>{};
  final _neverSkipped = <String>{};
  final _configs = <String, String?>{};
  DateTime? _started;

  Iterable<String> get roots => [
    Directory.current.path,
    for (final package in packages.packages)
      if (!isPinned(package.lib)) package.root,
  ];

  /// Watch can reload or redeclare any file.
  static void invalidate() {
    if (_file.existsSync()) {
      _locked(() {
        if (_file.existsSync()) {
          _file.deleteSync();
        }
      });
    }
  }

  /// Reserve this run before compiling. Watch declares even the files it
  /// skips, so it only restores their passes once declaration succeeded.
  UnchangedFiles begin(List<String> files) {
    final matches = <String, _Pass>{};
    _reserve(() {
      final stamps = <String, String>{};
      for (final file in files) {
        _configs[file] = _config(file);
        final pass = _passes.remove(file);
        if (pass != null && pass.key == _key && pass.config == _configs[file] && pass.current(file, stamps)) {
          matches[file] = pass;
        }
      }
      _removeOtherNames(files);
      if (!options.watch) {
        _passes.addAll(matches);
      }
    });
    return UnchangedFiles._(matches);
  }

  String? _config(String file) => sdk.isFlutter ? configOf(file) : null;

  /// Save the compiler's inputs before starting workers. Anything missing,
  /// including the test file itself, disqualifies a pass.
  void compiled(Iterable<String> paths) {
    final generated = Directory.current.uri.resolve('$outDir/').toFilePath();
    for (final path in paths) {
      if (isPinned(path) || path.startsWith(generated)) {
        continue;
      }
      final file = File(path);
      _compiled[path] = fileStamp(file);
      try {
        final source = file.readAsStringSync();
        if (startsIsolate(source)) {
          _starters.add(path);
        }
        if (FileComment.noSkipUnchanged.isIn(source)) {
          _neverSkipped.add(path);
        }
      } on FileSystemException {
        // We cannot rule out a separately loaded program.
        _starters.add(path);
      }
    }
    _started = DateTime.now();
  }

  bool get settled =>
      _key != null &&
      _key == _runKey(sdk, options, filter) &&
      _compiled.entries.every((it) => it.value != 'missing' && fileStamp(File(it.key)) == it.value);

  /// Positions are local to the file. A missing result, a failed retry or
  /// an incomplete recording leaves no pass for that file.
  void finish({
    required List<Declaration> declarations,
    required Map<int, TestResult> results,
    required Set<String> uncertain,
    required FileReads reads,
    required ImportGraph? graph,
    required UnchangedFiles reused,
  }) {
    if (!settled) {
      return;
    }
    final dependencies = graph?.inputs(_compiled.keys.toSet());
    final selected = <String, List<int>>{};
    for (final (index, test) in declarations.indexed) {
      if (matchesName(test.name, filter)) {
        (selected[test.file] ??= []).add(index);
      }
    }
    _passes.addAll(reused._files);
    for (final file in uncertain) {
      _passes.remove(file);
    }
    for (final MapEntry(key: file, value: indices) in selected.entries) {
      if (reused.files.contains(file) || uncertain.contains(file)) {
        continue;
      }
      final outcomes = [for (final i in indices) results[i]?.outcome];
      if (outcomes.any((it) => it != TestOutcome.passed && it != TestOutcome.skipped)) {
        continue;
      }
      final path = File(file).absolute.uri.toFilePath();
      final config = _configs[file];
      if (!_configs.containsKey(file) || config != _config(file)) {
        continue;
      }
      if (!_compiled.containsKey(path) ||
          config != null && !_compiled.containsKey(File(config).absolute.uri.toFilePath())) {
        continue;
      }
      final inputs = _readsOf(reads, {file, ?config});
      final sources = dependencies?[path] ?? _compiled.keys;
      if (inputs == null || _neverSkipped.contains(path) || sources.any(_starters.contains)) {
        continue;
      }
      _passes[file] = _Pass(
        key: _key!,
        config: config,
        sources: [for (final source in sources) (source, _compiled[source]!)],
        reads: inputs,
        names: [for (final i in indices) declarations[i].name],
        skipped: {
          for (final (i, outcome) in outcomes.indexed)
            if (outcome == TestOutcome.skipped) i,
        },
      );
    }
    _commit();
  }

  Map<String, String>? _readsOf(FileReads reads, Set<String> sources) {
    final started = _started;
    if (started == null || !reads.canReuse(sources)) {
      return null;
    }
    final inputs = <String, String>{};
    final cutoff = started.subtract(fileTimeLag);
    for (final read in reads.readsOf(sources)) {
      final path = read.path;
      final digest = _readDigest(path);
      final stat = File(path).statSync();
      if (read.kind != ReadKind.path ||
          digest == null ||
          !stat.modified.isBefore(cutoff) ||
          !stat.changed.isBefore(cutoff)) {
        return null;
      }
      inputs[path] = digest;
    }
    return inputs;
  }
}

File get _file => File('$outDir/results.json');

void _locked(void Function() body) {
  _file.parent.createSync(recursive: true);
  final lock = File('${_file.path}.lock').openSync(mode: FileMode.append);
  try {
    lock.lockSync(FileLock.blockingExclusive);
    body();
  } finally {
    lock.closeSync();
  }
}

String? _runKey(Sdk sdk, Options options, String? filter) {
  final assets = sdk.isFlutter ? bundledFingerprint() : '';
  if (sdk.isFlutter && assets.isEmpty) {
    return null;
  }
  return stableHash([
    Directory.current.path,
    assets,
    fileStamp(File(sdk.dart)),
    File('${sdk.dartSdk}/version').readAsStringSync(),
    ...compileFlags(sdk, options),
    options.isolation.name,
    '${options.isolateFonts} ${options.allowNetwork} ${options.dartFlags}',
    jsonEncode([filter, options.tags, options.excludeTags, testConfigEnvironment]),
    for (final path in [
      packageConfigPath,
      'pubspec.yaml',
      lockfilePath,
      ?nativeAssetsFile?.path,
      ..._nativeLibraries(),
    ])
      '${digestOfFile(realPath(path)) ?? fileStamp(File(path))}',
  ]);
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

String? _readDigest(String path) {
  if (realPath(path) != path) {
    return null;
  }
  final digest = digestOfFile(path);
  return digest == null ? null : '$digest:${File(path).statSync().mode}';
}

class _Pass {
  _Pass({
    required this.key,
    required this.config,
    required this.sources,
    required this.reads,
    required this.names,
    required this.skipped,
  });

  factory _Pass.fromJson(Map data, List<_Source> sources) => _Pass(
    key: data['key'] as String,
    config: data['config'] as String?,
    sources: [for (final index in data['sources'] as List) sources[index as int]],
    reads: Map.from(data['reads'] as Map),
    names: List.from(data['names'] as List),
    skipped: Set.from(data['skipped'] as List),
  );

  final String key;
  final String? config;
  final List<_Source> sources;
  final Map<String, String> reads;
  final List<String> names;
  final Set<int> skipped;

  bool current(String file, Map<String, String> stamps) =>
      _hasSource(file) &&
      (config == null || _hasSource(config!)) &&
      names.isNotEmpty &&
      sources.every((it) => stamps.putIfAbsent(it.$1, () => fileStamp(File(it.$1))) == it.$2) &&
      reads.entries.every((it) => _readDigest(it.key) == it.value);

  bool _hasSource(String file) {
    final path = File(file).absolute.uri.toFilePath();
    return sources.any((it) => it.$1 == path);
  }

  Map<String, Object?> toJson(Map<_Source, int> indices) => {
    'key': key,
    'config': config,
    'sources': [for (final source in sources) indices.putIfAbsent(source, () => indices.length)],
    'reads': reads,
    'names': names,
    'skipped': skipped.toList(),
  };
}

/// Saved passes that still match the selected files and their inputs.
class UnchangedFiles {
  const UnchangedFiles() : this._(const {});
  const UnchangedFiles._(this._files);

  final Map<String, _Pass> _files;
  Iterable<String> get files => _files.keys;
  int get skipped => _files.values.fold(0, (sum, it) => sum + it.skipped.length);
  int get passed => _files.values.fold<int>(0, (sum, it) => sum + it.names.length) - skipped;

  /// Confirm the actual selection before leaving any of it out. A change
  /// during startup or an ambiguous declaration invalidates the whole match.
  bool matches(List<Declaration> tests, String? filter) {
    final selected = <String, List<String>>{};
    final seen = <String>{};
    for (final test in tests) {
      if (!seen.add(test.name)) {
        return false;
      }
      if (matchesName(test.name, filter)) {
        (selected[test.file] ??= []).add(test.name);
      }
    }
    final stamps = <String, String>{};
    return _files.entries.every(
      (it) => jsonEncode(selected[it.key]) == jsonEncode(it.value.names) && it.value.current(it.key, stamps),
    );
  }

  Map<TestId, TestOutcome> outcomes(List<Declaration> tests, String? filter) {
    final ids = testIds(tests);
    final counts = <String, int>{};
    final restored = <TestId, TestOutcome>{};
    for (final (i, test) in tests.indexed) {
      final pass = _files[test.file];
      if (pass != null && matchesName(test.name, filter)) {
        final index = counts.update(test.file, (it) => it + 1, ifAbsent: () => 0);
        restored[ids[i]] = pass.skipped.contains(index) ? TestOutcome.skipped : TestOutcome.passed;
      }
    }
    return restored;
  }

  void restoreReads(FileReads into) {
    for (final MapEntry(key: file, value: pass) in _files.entries) {
      for (final path in pass.reads.keys) {
        // Redeclare on any change. We don't need to store when the read happened.
        into.restore(ReadKind.path, path, source: file, isDeclaring: true);
      }
    }
  }

  String describeSkipped() {
    String count(int n, String what) => '$n $what${n == 1 ? '' : 's'}';
    final results = [if (passed > 0) count(passed, 'passed test'), if (skipped > 0) count(skipped, 'skipped test')];
    return 'skipped ${count(files.length, 'unchanged test file')} with ${results.join(' and ')}';
  }
}
