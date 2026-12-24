import 'dart:io';

import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/reads.dart';

/// What the tests of this watch session read by path, null without one.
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
  final Map<(ReadKind, String), Map<String, bool>> _readers = {};

  /// Those that read too much to tell, or ended before they told.
  final Map<String, bool> _unknown = {};

  /// Adds one entry of the `reads` of a worker.
  void add(Map<Object?, Object?> message) {
    final source = message['source']! as String;
    final isDeclaring = message['declaring']! as bool;
    void addTo(Map<String, bool> readers) =>
        readers.update(source, (before) => before || isDeclaring, ifAbsent: () => isDeclaring);
    if (!message.containsKey(ReadKind.path.name)) {
      addUnknown(source, isDeclaring: isDeclaring);
      return;
    }
    for (final kind in ReadKind.values) {
      for (final path in (message[kind.name]! as List).cast<String>()) {
        final readers = _readers[(kind, path)];
        if (readers != null) {
          addTo(readers);
          continue;
        }
        // Both keys share the readers, an event can name either path.
        final added = _readers[(kind, realPath(path))] ??= {};
        _readers[(kind, path)] = added;
        addTo(added);
      }
    }
  }

  /// Any change can matter to [source] until it runs again.
  void addUnknown(String source, {bool isDeclaring = false}) =>
      _unknown[source] = isDeclaring || (_unknown[source] ?? false);

  /// [sources] tell anew what they read.
  void forgetUnknown(Iterable<String> sources) => sources.forEach(_unknown.remove);

  /// Everything read so far.
  Iterable<(ReadKind, String)> get paths => _readers.keys;

  bool isInScope(String path) => isReadInScope(path, roots) || isReadInScope(realPath(path), roots);

  /// The test files and configs that a change of [path] can matter to, and
  /// whether it can change the tests they declare. [isStructural] when it was
  /// created, deleted or moved, with everything below it.
  Map<String, bool> readersOf(String path, {required bool isStructural}) {
    final readers = <String, bool>{};
    void addAll(Map<String, bool>? some) =>
        some?.forEach((source, isDeclaring) => readers[source] = isDeclaring || (readers[source] ?? false));
    addAll(_unknown);
    for (final changed in {path, realPath(path)}) {
      for (final kind in ReadKind.values) {
        addAll(_readers[(kind, changed)]);
      }
      addAll(_readers[(ReadKind.list, File(changed).parent.path)]);
      for (var it = changed; it != File(it).parent.path; it = File(it).parent.path) {
        addAll(_readers[(ReadKind.tree, File(it).parent.path)]);
      }
      if (isStructural) {
        final below = withSeparator(changed);
        for (final MapEntry(key: (_, read), value: some) in _readers.entries) {
          if (read.startsWith(below)) {
            addAll(some);
          }
        }
      }
    }
    return readers;
  }
}
