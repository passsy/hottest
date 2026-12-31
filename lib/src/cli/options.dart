import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'package:boolean_selector/boolean_selector.dart';
import 'package:hottest/src/arguments.dart';
import 'package:hottest/src/processors.dart';
import 'package:hottest/src/project/sdk.dart';

/// The full name includes the test file and groups.
bool matchesName(String name, String? filter) => filter == null || name.contains(filter);

/// Leave room for compiler and GC threads on larger machines. On two
/// CPUs, rounding down to one worker would serialize file declaration.
int initialWorkerCount(int processors) => processors == 2 ? 2 : max(1, processors * 3 ~/ 4);

/// Leaves room for the editor and other apps, as a watcher runs next to them. A
/// busy Flutter worker takes more than one core. The pool then adapts.
int initialWatchWorkerCount(int processors) => max(min(2, processors), (processors * 0.55).round());

/// The options that take a value, `--name=value` or `--name value`,
/// besides [sdkFlags].
const valueOptions = {
  'name',
  'tags',
  'tag',
  'exclude-tags',
  'exclude-tag',
  'exclude',
  'total-shards',
  'shard-index',
  'test-randomize-ordering-seed',
  'workers',
  'isolation',
  'dart-define',
  'dart-flags',
  'coverage-path',
  'timeline-path',
  'live',
  'file-reporter',
  'fill-package-kernels-after',
};

/// The options without a value, `--no-<name>` turns one off.
const flagOptions = {
  'watch',
  'allow-network',
  'force-compile',
  'skip-unchanged',
  'verbose',
  'coverage',
  'timeline',
  'isolate-fonts',
  'memory-guard',
  'help',
  'version',
};

const sdkFlags = ['flutter-sdk', 'flutter-binary', 'flutter-command', 'dart-sdk', 'dart-binary', 'dart-command'];

/// The command line, with the names and abbreviations `flutter test` and
/// `dart test` take for the same options.
const argumentSpec = ArgumentSpec(
  options: {...valueOptions, ...sdkFlags},
  flags: flagOptions,
  repeatable: {'dart-define', 'tags', 'exclude-tags', 'file-reporter', 'exclude'},
  splitCommas: {'tags', 'exclude-tags', 'exclude'},
  aliases: {'tag': 'tags', 'exclude-tag': 'exclude-tags', 'concurrency': 'workers'},
  abbreviations: {'h': 'help', 'n': 'name', 't': 'tags', 'x': 'exclude-tags', 'j': 'workers'},
);

/// A wrong argument, reported to the caller without a stack trace.
class UsageException implements Exception {
  UsageException(this.message);

  final String message;
}

/// The boolean selectors of `--[option]`, which the workers parse again. An
/// invalid one is reported here, before the tests compile.
List<String> _selectors(Arguments args, String option) {
  final selectors = args.all(option);
  for (final selector in selectors) {
    try {
      BooleanSelector.parse(selector);
    } on FormatException catch (error) {
      throw UsageException('--$option takes a selector like "slow && !network", got "$selector": ${error.message}');
    }
  }
  return selectors;
}

/// How strictly workers isolate test state:
/// - [file]: each file runs in a fresh lightweight engine or Dart isolate
///   inside a warm worker, like `flutter test` / `dart test` (default).
/// - [test]: each test runs in a fresh lightweight engine or Dart isolate of
///   its own.
enum Isolation { file, test }

class Options {
  Options({
    required this.workers,
    this.autoScaleWorkers = false,
    this.memoryGuard = true,
    this.dartDefines = const [],
    required this.dartFlags,
    required this.name,
    this.tags = const [],
    this.excludeTags = const [],
    required this.forceCompile,
    this.skipUnchanged = false,
    required this.watch,
    required this.excludes,
    required this.paths,
    required this.isolation,
    this.isolateFonts = false,
    required this.verbose,
    required this.totalShards,
    required this.shardIndex,
    required this.seed,
    required this.fileReporters,
    required this.coveragePath,
    this.timelinePath,
    this.liveTimeline = true,
    this.liveLog = false,
    required this.allowNetwork,
    required this.sdk,
    this.fillPackageKernelsAfter,
    this.help = false,
    this.version = false,
  });

  factory Options.parse(List<String> arguments, {Map<String, String>? environment}) {
    final Arguments args;
    try {
      args = parseArguments(arguments, argumentSpec);
    } on ArgumentException catch (e) {
      throw UsageException(e.message);
    }
    String? value(String name) => args[name];

    final env = environment ?? Platform.environment;
    final rawMemoryGuard = env['HOTTEST_MEMORY_GUARD']?.trim();
    final defaultMemoryGuard = switch (rawMemoryGuard?.toLowerCase()) {
      null || '' || '1' || 'on' || 'true' || 'yes' => true,
      '0' || 'off' || 'false' || 'no' => false,
      _ => throw UsageException('HOTTEST_MEMORY_GUARD takes on/off, true/false, yes/no, or 1/0, got $rawMemoryGuard'),
    };
    final memoryGuard = args.flag('memory-guard', orElse: defaultMemoryGuard);

    final watch = args.flag('watch');
    final defaultWorkers = (watch ? initialWatchWorkerCount : initialWorkerCount)(availableProcessors());
    final totalShards = int.parse(value('total-shards') ?? '1');
    final shardIndex = int.parse(value('shard-index') ?? '0');
    if (shardIndex < 0 || shardIndex >= totalShards) {
      throw UsageException('--shard-index must be between 0 and ${totalShards - 1}');
    }
    final coveragePath = value('coverage-path') ?? (args.flag('coverage') ? 'coverage/lcov.info' : null);
    final skipUnchanged = args.flag('skip-unchanged');
    if (skipUnchanged && coveragePath != null) {
      throw UsageException('--coverage needs all tests to run, leave out --skip-unchanged');
    }
    if (skipUnchanged && totalShards > 1) {
      throw UsageException('--skip-unchanged does not work with --total-shards, as the shards would not fit together');
    }
    final seed = switch (value('test-randomize-ordering-seed')) {
      null || '0' => null,
      'random' => Random().nextInt(1 << 32),
      final number => int.parse(number),
    };
    if (skipUnchanged && seed != null) {
      throw UsageException('--test-randomize-ordering-seed shuffles all tests, leave out --skip-unchanged');
    }
    final fileReporters = [
      for (final reporter in args.all('file-reporter'))
        switch (reporter.split(':')) {
          [final format, ...final path] when (format == 'json' || format == 'junit') && path.isNotEmpty => (
            format: format,
            path: path.join(':'),
          ),
          _ => throw UsageException('--file-reporter takes json:<path> or junit:<path>, got $reporter'),
        },
    ];
    final isolation = switch (value('isolation')) {
      'file' || null => Isolation.file,
      'test' => Isolation.test,
      final other => throw UsageException('--isolation takes file or test, got $other'),
    };
    final explicitWorkers = int.tryParse(value('workers') ?? '');
    return Options(
      workers: explicitWorkers ?? defaultWorkers,
      autoScaleWorkers: explicitWorkers == null,
      memoryGuard: memoryGuard,
      dartDefines: args.all('dart-define'),
      dartFlags: value('dart-flags'),
      name: value('name'),
      tags: _selectors(args, 'tags'),
      excludeTags: _selectors(args, 'exclude-tags'),
      forceCompile: args.flag('force-compile'),
      skipUnchanged: skipUnchanged,
      watch: watch,
      isolation: isolation,
      isolateFonts: args.flag('isolate-fonts'),
      allowNetwork: args.flag('allow-network'),
      verbose: args.flag('verbose'),
      totalShards: totalShards,
      shardIndex: shardIndex,
      seed: seed,
      fileReporters: fileReporters,
      coveragePath: coveragePath,
      liveTimeline: switch (value('live')) {
        null || 'timeline' => true,
        'workers' || 'log' => false,
        final other => throw UsageException('--live takes timeline, workers or log, got $other'),
      },
      liveLog: value('live') == 'log',
      timelinePath: value('timeline-path') ?? (args.flag('timeline') ? 'build/hottest/timeline.html' : null),
      sdk: () {
        final requested = [
          for (final flag in sdkFlags)
            if (value(flag) != null) (flag: flag, value: value(flag)!),
        ];
        if (requested.length > 1) {
          throw UsageException('Pass only one of ${sdkFlags.map((it) => '--$it').join(', ')}');
        }
        return requested.firstOrNull;
      }(),
      excludes: {...args.all('exclude')},
      // An option hottest left out silently, like --plain-name, would run
      // other tests than asked, so the parser refuses unknown ones.
      paths: args.rest.isEmpty ? const ['test'] : args.rest,
      fillPackageKernelsAfter: switch (value('fill-package-kernels-after')) {
        null => null,
        final pid => int.parse(pid),
      },
      help: args.flag('help'),
      version: args.flag('version'),
    );
  }

  final int workers;

  /// Whether the pool may add extra workers mid-run when observed worker CPU
  /// stays far below available cores (disabled when `--workers` is passed).
  final bool autoScaleWorkers;

  /// Whether memory limits cap worker startup/scale-up, trigger emergency
  /// retirement, and recycle oversized Flutter workers by size
  /// (`--no-memory-guard` or `HOTTEST_MEMORY_GUARD=off` disables them while
  /// keeping the 200-engine cap).
  final bool memoryGuard;

  /// Internal: the pid of the run to fill the package kernels after.
  final int? fillPackageKernelsAfter;
  final bool help;
  final bool version;

  /// `--dart-define` values, `NAME=value`, like flutter test takes them.
  final List<String> dartDefines;
  final String? dartFlags;
  final String? name;

  /// `--tags` selectors, which a test's tags must all match, as in
  /// `flutter test`.
  final List<String> tags;

  /// `--exclude-tags` selectors, a test whose tags match any is left out.
  final List<String> excludeTags;

  bool get selectsTags => tags.isNotEmpty || excludeTags.isNotEmpty;

  final bool forceCompile;

  /// Leaves out the test files whose tests all passed before, with the same
  /// sources and files, see `SavedResults`.
  final bool skipUnchanged;
  final bool watch;

  /// Test files that can't share a worker with the others, like a file that
  /// installs a different test binding.
  final Set<String> excludes;

  /// Test files and directories to run, `test` without any.
  final List<String> paths;

  /// How strictly workers isolate test state, see [Isolation].
  final Isolation isolation;

  bool get isolatePerTest => isolation == Isolation.test;

  /// Recycle Flutter workers that loaded custom fonts (`FontLoader` /
  /// `loadFontFromList`) before running the next isolated unit (next test
  /// under [Isolation.test], next file under [Isolation.file]).
  ///
  /// Off by default because `flutter_tester` shares its native `FontCollection`
  /// across `Spawn()`ed engines with no unload API (flutter/flutter#78997,
  /// flutter/flutter#186925; tracked in passsy/hottest#39), and recycling a
  /// worker per font-loading test drops warm JIT.
  final bool isolateFonts;

  final bool verbose;

  /// Splits the tests round-robin into [totalShards] parts and runs the
  /// part at [shardIndex], like `flutter test --total-shards`.
  final int totalShards;
  final int shardIndex;

  /// Runs the tests in a shuffled order instead of longest first.
  final int? seed;

  final List<({String format, String path})> fileReporters;

  /// Where lcov coverage goes, null without `--coverage`.
  final String? coveragePath;
  final String? timelinePath;
  final bool liveTimeline;

  /// `--live=log`: the log a CI run prints, also in a terminal.
  final bool liveLog;

  /// Tests may reach the network, see `_NoNetwork` in the worker.
  final bool allowNetwork;

  /// The SDK to run with instead of the one the project's packages were
  /// resolved with: a Flutter or Dart SDK directory, a `flutter` or `dart`
  /// executable, or a command like `puro flutter`.
  final SdkRequest? sdk;

  String get dillSuffix {
    final defines = dartDefines.isEmpty ? '' : '_${dartDefines.join(',').hashCode.toRadixString(36)}';
    return defines;
  }
}
