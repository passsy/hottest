import 'dart:async';
import 'dart:io';

import 'package:hottest/src/project/paths.dart';

/// Watches directories one by one, for Linux, where a watch does not cover
/// subdirectories.
///
/// Such a watch ends with its directory. Nothing reports then that another one
/// takes its place, nor that a directory above it moves. So this also watches
/// the directories on the way to each one, from the outermost of [roots] down.
class DirectoryWatches {
  DirectoryWatches({required this.roots, required this.onEvent, required this.onReplaced, required this.onError});

  /// A directory outside them is not watched again once it is gone.
  final List<String> roots;

  /// Called for what happens right in a watched directory.
  final void Function(FileSystemEvent event) onEvent;

  /// Called when [path] came, went or was replaced, which is one of the watched
  /// [directories] or above them. They are watched again by then, but nothing
  /// reports what changed in them before that.
  final void Function(String path, Set<String> directories) onReplaced;

  /// Called when a watch fails while the directory still exists.
  final void Function(String directory, Object error) onError;

  final _directories = <String>{};
  final _subscriptions = <String, StreamSubscription<FileSystemEvent>>{};

  /// Watches [directories], also those that do not exist yet. Returns the
  /// existing ones that were not watched before.
  Set<String> add(Set<String> directories) {
    final before = {
      for (final directory in directories)
        if (_directories.contains(directory) && _subscriptions.containsKey(directory)) directory,
    };
    _directories.addAll(directories);
    for (final directory in directories) {
      _watchWithParents(directory);
    }
    return directories.difference(before).where(_subscriptions.containsKey).toSet();
  }

  Future<void> cancel() async {
    final subscriptions = [..._subscriptions.values];
    _subscriptions.clear();
    // All at once, an event in between would watch again.
    await Future.wait([for (final subscription in subscriptions) subscription.cancel()]);
  }

  void _watchWithParents(String directory) {
    // From the top, so a directory that is created meanwhile has an event when
    // it is not there yet.
    for (final it in [..._parentsOf(directory).toList().reversed, directory]) {
      if (!_subscriptions.containsKey(it) && Directory(it).existsSync()) {
        _watch(it);
      }
    }
  }

  /// The directories above [directory] up to its root, or up to the closest one
  /// that exists when the root is gone.
  Iterable<String> _parentsOf(String directory) sync* {
    final above = roots.where((it) => directory == it || directory.startsWith(withSeparator(it)));
    if (above.isEmpty) {
      return;
    }
    final root = above.reduce((a, b) => a.length <= b.length ? a : b);
    bool isRootFound = false;
    for (String it = directory; ; it = File(it).parent.path) {
      if (it != directory) {
        yield it;
      }
      isRootFound |= it == root;
      if ((isRootFound && Directory(it).existsSync()) || it == File(it).parent.path) {
        return;
      }
    }
  }

  void _watch(String directory) {
    var isFailed = false;
    _subscriptions[directory] = Directory(directory).watch().listen(
      (event) => _onEvent(directory, event),
      onError: (Object error) {
        // Otherwise it is gone since the check that it exists.
        if (Directory(directory).existsSync()) {
          isFailed = true;
          onError(directory, error);
        }
      },
      onDone: () {
        _subscriptions.remove(directory);
        // Again it would fail again. Otherwise the directory was deleted or
        // moved, which nothing else reports for a root.
        if (!isFailed) {
          _forget(directory);
          _replaced(directory);
        }
      },
    );
  }

  void _onEvent(String directory, FileSystemEvent event) {
    if (_directories.contains(directory)) {
      onEvent(event);
    }
    switch (event) {
      case FileSystemCreateEvent():
        _replaced(event.path);
      case FileSystemDeleteEvent():
        _forget(event.path);
        _replaced(event.path);
      case FileSystemMoveEvent(:final destination):
        _forget(event.path);
        _replaced(event.path);
        if (destination != null) {
          _forget(destination);
          _replaced(destination);
        }
      case FileSystemModifyEvent():
        break;
    }
  }

  /// Ends the watches at and below [path], which follow a moved directory to
  /// its new place.
  void _forget(String path) {
    final below = withSeparator(path);
    _subscriptions.removeWhere((directory, subscription) {
      if (directory != path && !directory.startsWith(below)) {
        return false;
      }
      unawaited(subscription.cancel());
      return true;
    });
  }

  void _replaced(String path) {
    final below = withSeparator(path);
    final directories = _directories.where((it) => it == path || it.startsWith(below)).toSet();
    if (directories.isEmpty) {
      return;
    }
    for (final directory in directories) {
      _watchWithParents(directory);
    }
    onReplaced(path, directories);
  }
}
