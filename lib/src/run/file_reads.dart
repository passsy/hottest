import 'dart:io';

import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/reads.dart';

/// What the tests read by path, null when nobody needs it.
FileReads? fileReads;

/// The files and directories that tests read by their path, as the workers
/// report them.
class FileReads {
  /// Changes count below [roots], also by their paths without symlinks.
  FileReads(Iterable<String> roots)
    : roots = {
        for (final root in roots) ...[root, realPath(root)],
      }.toList();

  final List<String> roots;

  /// The test files and configs that read something, and whether they did
  /// while they declared their tests. A read is never forgotten: a needless
  /// rerun costs less than a missed one.
  ///
  /// shortcut: new names in every run add up for the whole session. Forget the
  /// oldest once tens of thousands of them make it slow.
  final Map<(ReadKind, String), Map<String, bool>> _readers = {};

  /// Those that read too much to tell, or ended before they told.
  final Set<String> _unknown = {};

  /// Those that did so while they declared their tests.
  final Set<String> _unknownDeclaring = {};

  final Set<String> _unsupported = {};

  /// Adds one entry of the `reads` of a worker.
  void add(Map<Object?, Object?> message) {
    final source = message['source']! as String;
    final isDeclaring = message['declaring']! as bool;
    void addTo(Map<String, bool> readers) =>
        readers.update(source, (before) => before || isDeclaring, ifAbsent: () => isDeclaring);
    if (message['unsupported'] == true) {
      _unsupported.add(source);
    }
    if (message['isComplete'] == false) {
      (isDeclaring ? _unknownDeclaring : _unknown).add(source);
    }
    for (final kind in ReadKind.values) {
      for (final path in (message[kind.name]! as List).cast<String>()) {
        addTo(_readers[(kind, path)] ??= {});
        // Resolved each time, as a symlink can lead to another place now.
        final real = realPath(path);
        if (real != path) {
          addTo(_readers[(kind, real)] ??= {});
          for (final link in linksTo(path).where(isInScope)) {
            addTo(_readers[(ReadKind.path, link)] ??= {});
          }
        }
      }
    }
  }

  /// Adds a read that an earlier hottest noted.
  void restore(ReadKind kind, String path, {required String source, required bool isDeclaring}) =>
      (_readers[(kind, path)] ??= {}).update(source, (it) => it || isDeclaring, ifAbsent: () => isDeclaring);

  /// What [sources] read.
  Iterable<({ReadKind kind, String path, String source, bool isDeclaring})> readsOf(Set<String> sources) sync* {
    for (final MapEntry(key: (kind, path), value: readers) in _readers.entries) {
      for (final source in sources) {
        final isDeclaring = readers[source];
        if (isDeclaring != null) {
          yield (kind: kind, path: path, source: source, isDeclaring: isDeclaring);
        }
      }
    }
  }

  bool canReuse(Set<String> sources) =>
      !sources.any((it) => _unsupported.contains(it) || _unknown.contains(it) || _unknownDeclaring.contains(it));

  /// Any change can matter to [source] until it runs again.
  void addUnknown(String source) => _unknown.add(source);

  /// Those of [sources] that currently have unknown reads.
  Set<String> unknownOf(Iterable<String> sources) => {
    for (final source in sources)
      if (_unknown.contains(source)) source,
  };

  /// All tests of [sources] run now and tell anew what they read.
  void forgetUnknown(Iterable<String> sources) => _unknown.removeAll(sources);

  /// All files declare their tests in new workers now.
  void forgetUnknownDeclaring() => _unknownDeclaring.clear();

  /// Whether any change can matter, not only one of [paths].
  bool get hasUnknown => _unknown.isNotEmpty || _unknownDeclaring.isNotEmpty;

  /// Everything read so far.
  Iterable<(ReadKind, String)> get paths => _readers.keys;

  /// Those read while a file declared its tests.
  Iterable<String> get declaringPaths => {
    for (final MapEntry(key: (_, path), value: readers) in _readers.entries)
      if (readers.containsValue(true)) path,
  };

  bool isInScope(String path) => isReadInScope(path, roots) || isReadInScope(realPath(path), roots);

  /// Those that named [path] itself, without the ones that read too much to
  /// tell.
  Iterable<String> namersOf(String path) => {
    for (final it in {path, realPath(path)}) ...?_readers[(ReadKind.path, it)]?.keys,
  };

  /// The test files and configs that a change of [path] can matter to, and
  /// whether it can change the tests they declare. [isStructural] when it was
  /// created, deleted or moved, with everything below it.
  Map<String, bool> readersOf(String path, {required bool isStructural, required bool isDirectory}) {
    bool isVisible(String directory, String path) => isVisibleBelow(directory, path, isDirectory: isDirectory);
    final readers = <String, bool>{};
    void addAll(Map<String, bool>? some) =>
        some?.forEach((source, isDeclaring) => readers[source] = isDeclaring || (readers[source] ?? false));
    if (roots.any((it) => isVisible(it, path) || isVisible(it, realPath(path)))) {
      addAll({for (final source in _unknown) source: false, for (final source in _unknownDeclaring) source: true});
    }
    for (final changed in {path, realPath(path)}) {
      for (final some in _directReadersOf(changed, isStructural: isStructural)) {
        addAll(some);
      }
      addAll(_readers[(ReadKind.list, File(changed).parent.path)]);
      for (String it = changed; it != File(it).parent.path; it = File(it).parent.path) {
        final directory = File(it).parent.path;
        if (isVisible(directory, changed)) {
          addAll(_readers[(ReadKind.tree, directory)]);
        }
      }
    }
    return readers;
  }

  /// Readers of [changed] itself (any kind) and, when [isStructural], anything
  /// below it.
  Iterable<Map<String, bool>> _directReadersOf(String changed, {required bool isStructural}) sync* {
    for (final kind in ReadKind.values) {
      if (_readers[(kind, changed)] case final some?) {
        yield some;
      }
    }
    if (isStructural) {
      final below = withSeparator(changed);
      for (final MapEntry(key: (_, read), value: some) in _readers.entries) {
        if (read.startsWith(below)) {
          yield some;
        }
      }
    }
  }

  /// The directory through which the tests know [path]: the closest one that
  /// each test file with a read of [path] also lists. Null when one reads it
  /// by its name alone, or lists only the package itself.
  String? listedDirectoryOf(String path, {required bool isStructural, required bool isDirectory}) {
    final paths = {path, realPath(path)};
    final byName = {
      for (final changed in paths)
        for (final some in _directReadersOf(changed, isStructural: isStructural)) ...some.keys,
    };
    for (final changed in paths) {
      final parent = File(changed).parent.path;
      for (String it = changed; it != File(it).parent.path; it = File(it).parent.path) {
        final directory = File(it).parent.path;
        if (roots.contains(directory)) {
          break;
        }
        final listers = {
          if (isVisibleBelow(directory, changed, isDirectory: isDirectory))
            ...?_readers[(ReadKind.tree, directory)]?.keys,
          if (directory == parent) ...?_readers[(ReadKind.list, directory)]?.keys,
        };
        if (listers.isNotEmpty && listers.containsAll(byName)) {
          return directory;
        }
      }
    }
    return null;
  }
}
