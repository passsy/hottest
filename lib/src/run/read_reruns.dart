import 'dart:io';

import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/reads.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:hottest/src/run/watch_rerun.dart';

/// Decides which test files `--watch` runs again when files change that tests
/// read by their path.
///
/// Tests can write the files they read. A change during their run reruns them
/// once, but not in every run after that.
class ReadReruns {
  ReadReruns({
    required this.reads,
    required this.windows,
    required this.testFiles,
    required this.configOf,
    required this.isAsCompiled,
    this.files = const ReadFiles(),
    this.now = DateTime.now,
    bool? isMacOS,
  }) : isMacOS = isMacOS ?? Platform.isMacOS,
       _sessionStart = now(),
       _runStart = now();

  final FileReads reads;
  final FileRunWindows windows;

  /// Those that compile.
  final Set<String> testFiles;

  /// The `flutter_test_config.dart` that wraps a test file.
  final String? Function(String testFile) configOf;

  /// Whether the file at a path is a source with the content the tests run.
  final bool Function(String path) isAsCompiled;

  final ReadFiles files;
  final DateTime Function() now;
  final bool isMacOS;

  final DateTime _sessionStart;
  DateTime _runStart;
  DateTime? _previousRunStart;

  /// Null until the first run ended.
  DateTime? _runEnd;
  bool _isRunning = false;

  /// The changes of files that tests can read, until the tests ran with them.
  final Map<String, ReadChange> _changes = {};

  /// When the files changed that the tests ran with last.
  final Map<String, FileTimes> _handled = {};

  /// Content fingerprints of files read by tests, so no-op rewrites with
  /// identical bytes do not trigger needless reruns.
  final Map<String, FileDigest> _digests = {};

  /// The files that tests read and that were there before they ran.
  final Set<String> _older = {};

  /// The changes of the run before that test files ran again for.
  final Set<WriterKey> _reruns = {};

  /// Those that happened again then.
  final Set<WriterKey> _writers = {};

  /// How often a file ran again in a row for a change of its own run.
  final Map<String, int> _rerunsInARow = {};

  bool _hasCheckedDeclaring = false;

  /// Whether a file changed that a test file read while it declared its tests.
  /// Also without a rerun, as the next run would look for the tests of before.
  bool _needsNewWorkers = false;

  /// Declares the tests with [body], in new workers when they depend on a file
  /// that changed.
  Future<T> declare<T>(Future<T> Function({required bool inNewWorkers}) body) async {
    final inNewWorkers = _needsNewWorkers;
    _needsNewWorkers = false;
    windows.startDeclaring(now());
    try {
      if (inNewWorkers) {
        reads.forgetUnknownDeclaring();
      }
      return await body(inNewWorkers: inNewWorkers);
    } finally {
      windows.endDeclaring(now());
    }
  }

  /// Runs tests with [body], then looks for what nothing watched meanwhile, see
  /// [catchUp].
  Future<T> run<T>(
    Future<T> Function() body, {
    required Set<String> Function() watchReads,
    required void Function(String path, {required bool isStructural, DateTime? eventAt}) onChange,
  }) async {
    final result = await whileTestsRun(body);
    catchUp(watchReads: watchReads, onChange: onChange);
    return result;
  }

  /// Watches what the tests read by now with [watchReads], which returns the
  /// directories that nothing watched before. Calls [onChange] for the files
  /// that changed before that.
  void catchUp({
    required Set<String> Function() watchReads,
    required void Function(String path, {required bool isStructural, DateTime? eventAt}) onChange,
  }) {
    if (_runEnd == null && !_isRunning) {
      // With nothing to run at startup, still check what changed during
      // declaration and count later saves as outside the run.
      _runStart = now();
      _runEnd = _runStart;
    }
    for (final (:path, :isStructural, :eventAt) in _unwatchedChanges(watchReads())) {
      onChange(path, isStructural: isStructural, eventAt: eventAt);
    }
    _rememberUntouched();
  }

  /// Runs the test files that read what changed, together with [carried], those
  /// that an interrupted run left.
  ///
  /// Calls [onTaken] when tests read one of the changes, also when none of them
  /// reruns. [run] gets the changes to name as the reason, none when only
  /// [carried] run.
  Future<void> rerunReaders({
    required Set<String> carried,
    required void Function(ReadersToRun taken) onTaken,
    required Future<void> Function() declareAgain,
    required Future<void> Function(Set<String> files, Set<ChangedRead> changed) run,
  }) async {
    if (!hasReaders) {
      _changes.clear();
      if (carried.isNotEmpty) {
        await whileTestsRun(() => run(carried, const {}));
      }
      return;
    }
    final changed = changedReads();
    final taken = take(const {});
    onTaken(taken);
    if (taken.files.isNotEmpty) {
      await _runAgain(() => run({...taken.files, ...carried}, changed), declareAgain: declareAgain);
    } else if (carried.isNotEmpty) {
      await whileTestsRun(() => run(carried, const {}));
    }
  }

  /// Runs all test files, whatever changed.
  Future<void> rerunAll({
    required void Function(ReadersToRun taken) onTaken,
    required Future<void> Function() declareAgain,
    required Future<void> Function() run,
  }) async {
    onTaken(take(null));
    await _runAgain(run, declareAgain: declareAgain);
  }

  Future<void> _runAgain(Future<void> Function() run, {required Future<void> Function() declareAgain}) {
    return whileTestsRun(() async {
      if (_needsNewWorkers) {
        await declareAgain();
      }
      await run();
    });
  }

  /// Whatever changes during [body] can be the work of the tests, which also
  /// write files while they declare. Calls can nest.
  Future<T> whileTestsRun<T>(Future<T> Function() body) async {
    if (_isRunning) {
      return body();
    }
    _isRunning = true;
    // Keep the startup declaration window for the first run, which follows
    // [declare] outside of this call.
    if (_runEnd != null) {
      _previousRunStart = _runStart;
      windows.beginRun();
    }
    _runStart = now();
    try {
      return await body();
    } finally {
      _isRunning = false;
      _runEnd = now();
    }
  }

  /// Whether a run can have changed [path].
  bool isOfRun(String path) {
    final end = _runEnd;
    if (_isRunning || end == null) {
      return true;
    }
    // An event can be late.
    final at = _changedAt(path);
    return at == null ? now().difference(end) < const Duration(seconds: 1) : !at.isAfter(end);
  }

  /// Notes a change of [path], which [isStructural] when it was created,
  /// deleted or moved. False when it can't matter to a test.
  bool add(String path, {required bool isStructural, bool isDirectory = false, DateTime? eventAt}) {
    // A directory is also modified when something in it is, which has an event
    // of its own.
    final canBeRead = (isStructural || !isDirectory) && reads.isInScope(path);
    if (!canBeRead || _isFromBefore(path) || _isHandled(path)) {
      return false;
    }
    final before = _changes[path];
    _changes[path] = (
      isStructural: isStructural || (before?.isStructural ?? false),
      // The event of one that is gone does not tell.
      isDirectory: files.typeOf(path) != FileSystemEntityType.file,
      eventAt: eventAt ?? now(),
      changedAt: _changedAt(path) ?? before?.changedAt,
      wasExisting: before?.wasExisting ?? _isKnown(path),
    );
    return true;
  }

  /// Whether a test read one of the changed files.
  bool get hasReaders =>
      _changes.entries.any((it) => !_isUnchanged(it.key) && _directReadersOf(it.key, it.value).isNotEmpty);

  /// The changed files that tests read, but for those at [except]. Without the
  /// goldens they updated, and what they write in every run.
  Set<ChangedRead> changedReads({Set<String> except = const {}}) => {
    for (final MapEntry(key: path, value: change) in _changes.entries)
      if (!except.contains(path) && !_isUnchanged(path))
        if (_readersOf(path, change) case final readers
            when readers.isNotEmpty &&
                !_isGoldenUpdate(path, change, readers) &&
                !_isSelfWritten(path, change, readers))
          _named(path, change),
  };

  /// How the tests that read [path] know it.
  ChangedRead _named(String path, ReadChange change) =>
      switch (reads.listedDirectoryOf(path, isStructural: change.isStructural, isDirectory: change.isDirectory)) {
        final directory? => (path: directory, isInDirectory: true),
        null => (path: path, isInDirectory: false),
      };

  /// The changed files that make the results of [ranFiles] outdated.
  Set<ChangedRead> outdatedFor(Set<String> ranFiles) {
    final outdated = <ChangedRead>{};
    _changes.forEach((path, change) {
      if (_isUnchanged(path)) {
        return;
      }
      final readers = _readersOf(path, change);
      final ranReaders = readers.keys.where(ranFiles.contains).toList();
      if (ranReaders.isEmpty || _isGoldenUpdate(path, change, readers)) {
        return;
      }
      final isOfReaders = _isChangeOfRun(change, readers);
      if (!isOfReaders || !ranReaders.every((source) => _isKnownWriter(source, path, change))) {
        outdated.add(_named(path, change));
      }
    });
    return outdated;
  }

  /// A changed file that is worth to interrupt the run for, null without one.
  ChangedRead? get interruptingRead {
    for (final MapEntry(key: path, value: change) in _changes.entries) {
      if (_isUnchanged(path)) {
        continue;
      }
      final readers = _readersOf(path, change);
      // Often the work of the test itself. It runs again after this run.
      if (readers.isNotEmpty && !_isChangeOfRun(change, readers)) {
        return _named(path, change);
      }
    }
    return null;
  }

  /// The test files to run for the changes so far, which it clears. [willRun]
  /// are those that run anyway, null for all.
  ReadersToRun take(Set<String>? willRun) {
    final toRun = <String>{};
    final ofRun = <String>{};
    final newReruns = <WriterKey>{};
    final configs = <String>{};
    final skipped = <String, String>{};
    _changes.forEach((path, change) {
      if (_isUnchanged(path)) {
        return;
      }
      final readers = _readersOf(path, change);
      final changedConfigs = readers.keys.where((it) => !testFiles.contains(it)).toSet();
      configs.addAll(changedConfigs);
      final changeOfRun = _isChangeOfRun(change, readers);
      final isGolden = _isGoldenUpdate(path, change, readers);
      readers.forEach((source, declaring) {
        if (changedConfigs.contains(source)) {
          return;
        }
        _needsNewWorkers |= declaring;
        if (!changeOfRun) {
          // A real save outside the test's run clears any prior suppression
          // for this (source, path).
          _writers.remove((source: source, target: path, isCreated: false));
          toRun.add(source);
          return;
        }
        if (willRun != null && !willRun.contains(source)) {
          if (isGolden) {
            return;
          }
          if (_isKnownWriter(source, path, change)) {
            _writers.addAll(_writerKeys(source, path, change));
            skipped[source] = path;
            return;
          }
          ofRun.add(source);
          newReruns.addAll(_writerKeys(source, path, change));
        } else {
          toRun.add(source);
        }
      });
    });
    _remember();
    bool runsAnyway(String source) => toRun.contains(source) || (willRun?.contains(source) ?? true);
    // Only the last ones, saves of two files in turn look the same otherwise.
    _reruns
      ..removeWhere((it) => runsAnyway(it.source) || ofRun.contains(it.source))
      ..addAll(newReruns.where((it) => !runsAnyway(it.source)));
    _rerunsInARow.removeWhere((source, _) => runsAnyway(source));
    for (final source in ofRun.difference(toRun)) {
      _rerunsInARow.update(source, (count) => count + 1, ifAbsent: () => 1);
    }
    toRun.addAll(ofRun);
    skipped.removeWhere((file, _) => toRun.contains(file));
    return (files: toRun, skipped: skipped, configs: configs);
  }

  /// Clears the changes before the tests read them, so a save from now on has
  /// a later time and digest.
  void _remember() {
    for (final MapEntry(key: path, value: change) in _changes.entries) {
      if (change.isStructural) {
        // A directory that another one replaced has other files now.
        final below = withSeparator(path);
        _digests.removeWhere((it, _) => it.startsWith(below));
      }
      if (files.timesOf(path) case final times?) {
        _handled[path] = times;
      }
      if (files.digestOf(path) case final digest?) {
        _digests[path] = digest;
      } else {
        _digests.remove(path);
      }
    }
    _changes.clear();
  }

  /// The files that changed before anything watched them: those in
  /// [newDirectories], which are watched since the run, and once those that
  /// changed while the session declared its tests.
  // shortcut: not the files of a directory that a test listed while it
  // declared, only new and deleted ones. Compare those too if someone misses
  // one.
  List<({String path, bool isStructural, DateTime? eventAt})> _unwatchedChanges(Set<String> newDirectories) {
    final isFirst = !_hasCheckedDeclaring;
    _hasCheckedDeclaring = true;
    return [
      if (newDirectories.isNotEmpty)
        for (final (_, path) in reads.paths)
          if (newDirectories.any((it) => path.startsWith(withSeparator(it))))
            if (_changedAt(path)?.isAfter(_runStart) ?? false)
              (path: path, isStructural: !_isKnown(path), eventAt: null),
      if (isFirst)
        for (final path in reads.declaringPaths)
          if (_changedAt(path) case final at? when at.isAfter(_sessionStart) && at.isBefore(_runStart))
            (path: path, isStructural: false, eventAt: at),
    ];
  }

  /// Records existing files and their content to ignore no-op rewrites.
  /// A creation event can arrive after the next run. Until then, keep the
  /// file new so a different name in the same directory counts as a repeat.
  void _rememberUntouched() {
    final start = _previousRunStart ?? _runStart;
    final digestBefore = _runStart.subtract(const Duration(seconds: 1));
    for (final (kind, path) in reads.paths) {
      if (kind != ReadKind.path || _changes.containsKey(path) || _digests.containsKey(path)) {
        continue;
      }
      final changedAt = _changedAt(path);
      if (changedAt == null) {
        continue;
      }
      // A file old enough to fingerprint is already outside the window
      // for attributing a late event to this run.
      if (changedAt.isBefore(digestBefore)) {
        _older.add(path);
        if (files.digestOf(path) case final digest?) {
          _digests[path] = digest;
        }
      } else if (_predatesRun(changedAt, start)) {
        _older.add(path);
      }
    }
  }

  // A whole-second timestamp on Windows can refer to any point in that second.
  bool _predatesRun(DateTime changedAt, DateTime start) {
    if (changedAt.millisecond == 0 && changedAt.microsecond == 0) {
      return changedAt.isBefore(start.copyWith(millisecond: 0, microsecond: 0));
    }
    return changedAt.isBefore(start);
  }

  DateTime? _changedAt(String path) => files.timesOf(path)?.latest;

  /// Whether [path] was there before a change of it.
  bool _isKnown(String path) => _older.contains(path) || _handled.containsKey(path);

  /// macOS also reports changes from shortly before the session.
  bool _isFromBefore(String path) => isMacOS && (_changedAt(path)?.isBefore(_sessionStart) ?? false);

  /// macOS can report one save several times, also after the tests ran for it.
  bool _isHandled(String path) {
    final times = isMacOS ? files.timesOf(path) : null;
    return times != null && _handled[path] == times;
  }

  bool _isUnchanged(String path) {
    if (isAsCompiled(path)) {
      return true;
    }
    final before = _digests[path];
    return before != null && files.digestOf(path) == before;
  }

  Map<String, bool> _directReadersOf(String path, ReadChange change) =>
      reads.readersOf(path, isStructural: change.isStructural, isDirectory: change.isDirectory);

  /// The readers of [path], with the test files that a config among them wraps.
  Map<String, bool> _readersOf(String path, ReadChange change) {
    final readers = {..._directReadersOf(path, change)};
    final configs = readers.keys.where((it) => !testFiles.contains(it)).toSet();
    if (configs.isNotEmpty) {
      for (final file in testFiles) {
        if (configs.contains(configOf(file))) {
          readers[file] = true;
        }
      }
    }
    return readers;
  }

  /// Whether [change] happened during the execution (or declaration) of any
  /// test file in [readers], rather than while unrelated tests ran.
  bool _isChangeOfRun(ReadChange change, Map<String, bool> readers) => windows.wasActive(
    readers.keys,
    eventAt: change.eventAt,
    changedAt: change.changedAt,
    includeDeclaring: readers.containsValue(true),
  );

  /// Whether the tests can have updated the golden at [path]. They delete none,
  /// and only update goldens while executing, not while declaring tests.
  bool _isGoldenUpdate(String path, ReadChange change, Map<String, bool> readers) =>
      path.toLowerCase().endsWith('.png') &&
      files.typeOf(path) != FileSystemEntityType.notFound &&
      windows.wasActive(readers.keys, eventAt: change.eventAt, changedAt: change.changedAt);

  Set<WriterKey> _writerKeys(String source, String path, ReadChange change) {
    bool isNew(ReadChange? change) => change != null && change.isStructural && !change.wasExisting;
    // A new name in every run, also of the directories above it.
    // Linux reports only the topmost one.
    String directory = File(path).parent.path;
    for (String it = directory; it != File(it).parent.path; it = File(it).parent.path) {
      if (isNew(_changes[it])) {
        directory = File(it).parent.path;
      }
    }
    return {
      (source: source, target: path, isCreated: false),
      if (isNew(change)) (source: source, target: directory, isCreated: true),
    };
  }

  /// Whether [source] itself writes [path] in every run, and would run forever.
  bool _isKnownWriter(String source, String path, ReadChange change) =>
      _writerKeys(source, path, change).any((it) => _writers.contains(it) || _reruns.contains(it)) ||
      (_rerunsInARow[source] ?? 0) >= 5;

  /// Whether only tests that write [path] in every run changed it.
  bool _isSelfWritten(String path, ReadChange change, Map<String, bool> readers) =>
      _isChangeOfRun(change, readers) &&
      readers.keys.where(testFiles.contains).every((it) => _isKnownWriter(it, path, change));
}

/// The test files to run, those that did not rerun for a change of their own
/// run, by its path, and the configs that read a changed file.
typedef ReadersToRun = ({Set<String> files, Map<String, String> skipped, Set<String> configs});

/// A changed file that tests read, or the directory they only find it in.
typedef ChangedRead = ({String path, bool isInDirectory});

/// How a file changed that tests can read: with everything below it, when the
/// event arrived, its stat time, and whether the file already existed before.
typedef ReadChange = ({bool isStructural, bool isDirectory, DateTime eventAt, DateTime? changedAt, bool wasExisting});

/// On Windows, `changed` is when the file was created.
typedef FileTimes = ({DateTime modified, DateTime changed});

extension LatestFileTime on FileTimes {
  /// When the file got its content or its place: one that was moved keeps when
  /// it was modified.
  DateTime get latest => changed.isAfter(modified) ? changed : modified;
}

/// The files on disk, as [ReadReruns] looks at them.
class ReadFiles {
  const ReadFiles();

  /// Null when the file at [path] is gone, or a symlink, as the times are those
  /// of the file it leads to.
  FileTimes? timesOf(String path) {
    if (FileSystemEntity.isLinkSync(path)) {
      return null;
    }
    final stat = FileStat.statSync(path);
    if (stat.type == FileSystemEntityType.notFound) {
      return null;
    }
    return (modified: stat.modified, changed: stat.changed);
  }

  FileDigest? digestOf(String path) => digestOfFile(path);

  FileSystemEntityType typeOf(String path) => FileSystemEntity.typeSync(path);
}
