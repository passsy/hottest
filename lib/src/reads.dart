/// Notes which files tests read by their path, in the process of the tests.
library;

import 'dart:io';

/// How a test read a path: the path itself, the entries of a directory, or
/// everything below it.
enum ReadKind { path, list, tree }

/// The images that flutter_test writes for a failed golden.
final _failedGolden = RegExp(r'(^|/)failures/[^/]*_(masterImage|testImage|isolatedDiff|maskedDiff)\.png$');

/// Whether a change of [path] can matter to a test that read it: a file below
/// one of [roots], and no output of a build or of a golden that failed.
bool isReadInScope(String path, Iterable<String> roots, {bool? isWindows}) {
  final ignoresCase = isWindows ?? Platform.isWindows;
  final separator = ignoresCase ? r'\' : '/';
  // A test can write the drive or the project in another case.
  String fold(String it) => ignoresCase ? it.toLowerCase() : it;
  bool isInRoot = false;
  // A package can be in another one, each has its own outputs.
  for (final root in roots) {
    final prefix = '$root$separator';
    if (path.length >= prefix.length && fold(path.substring(0, prefix.length)) == fold(prefix)) {
      final segments = path.substring(prefix.length).split(separator);
      const outputs = {'build', '.dart_tool', '.git'};
      if (outputs.contains(fold(segments.first)) || _failedGolden.hasMatch(segments.join('/'))) {
        return false;
      }
      isInRoot = true;
    }
    isInRoot |= fold(path) == fold(root);
  }
  return isInRoot;
}

/// Whether [path] is below [directory] and not in a hidden directory there, or
/// one itself when it [isDirectory]. Editors and other tools write to these all
/// the time, a test that lists everything does not mean them.
bool isVisibleBelow(String directory, String path, {required bool isDirectory}) {
  final prefix = directory.endsWith(Platform.pathSeparator) ? directory : '$directory${Platform.pathSeparator}';
  if (!path.startsWith(prefix)) {
    return false;
  }
  final segments = path.substring(prefix.length).split(Platform.pathSeparator);
  return !segments.take(isDirectory ? segments.length : segments.length - 1).any((it) => it.startsWith('.'));
}

/// The [IOOverrides] of a test process, which note paths and change nothing.
///
/// Files are noted when their object is made, as wrapping a [File] would show
/// in the tests. A [Directory] is also made for each `File.parent`, so it is
/// wrapped to note only what is read of it.
final class ReadRecorder extends IOOverrides {
  ReadRecorder(this._roots, {bool? isWindows, IOOverrides? directories})
    : _isWindows = isWindows ?? Platform.isWindows,
      _windowsRoots = (isWindows ?? Platform.isWindows)
          ? [for (final root in _roots) root.replaceAll('/', r'\').toLowerCase()]
          : const [],
      _id = (_isolate, _nextId++) {
    _recorders[_id] = WeakReference<ReadRecorder>(this);
    _finalizer.attach(this, _id);
    _getDirectory = directories?.getCurrentDirectory ?? super.getCurrentDirectory;
    _setDirectory = directories?.setCurrentDirectory ?? super.setCurrentDirectory;
    resetDirectory();
  }

  static final int _isolate = identityHashCode(_recorders);
  static int _nextId = 0;
  static final Map<(int, int), WeakReference<ReadRecorder>> _recorders = {};
  static final Finalizer<(int, int)> _finalizer = Finalizer<(int, int)>(_recorders.remove);

  final (int, int) _id;
  final List<String> _roots;
  late final Directory Function() _getDirectory;
  late final void Function(String) _setDirectory;
  final bool _isWindows;
  final List<String> _windowsRoots;

  /// Record the directory with each relative path so [take] resolves it only there.
  final Set<(ReadKind, String, String?)> _reads = {};

  /// The relative paths of the files and links that this test file has. It can
  /// use them later, in another working directory.
  final Set<String> _kept = {};

  /// Path and where it was first noted. A directory listing only notes the directory.
  final List<(String, String?)> _relative = [];
  bool _canLeaveDirectory = false;
  bool _incomplete = false;

  /// How many paths we already sent for each project directory.
  final Map<String, int> _noted = {};

  String? _lastFile;

  /// The one of now, also after a test deleted it.
  String _workingDirectory = '';

  /// More would cost more than running the file again on every change.
  static const _limit = 2000;

  /// Of the paths as the tests write them, before most turn out to be outside
  /// the project.
  static const _rawLimit = 10 * _limit;

  /// Called with each file below the roots as soon as a test names it, once. A
  /// test that writes it is then known before the change is seen, not only when
  /// the test ends. Called again the next time when it returns false.
  bool Function(String path)? onFile;
  final Set<String> _announced = {};

  /// The paths as tests write them that need no look again, in the working
  /// directory of now.
  final Set<String> _looked = {};

  static final _windowsAbsolute = RegExp(r'^[a-zA-Z]:[/\\]');
  static final _unnormalized = RegExp(r'(^|[/\\])\.{1,2}($|[/\\])|[/\\]{2}');

  static final _parent = RegExp(r'(^|[/\\])\.\.($|[/\\])');
  static final _windowsRelative = RegExp(r'^([a-zA-Z]:|[/\\])');

  void note(ReadKind kind, String path) {
    // Tests that work in a temp directory can make thousands of those.
    if (!_isOutside(path) && _reads.length <= _rawLimit) {
      final absolute = _isWindows ? _windowsAbsolute.hasMatch(path) : path.startsWith('/');
      _reads.add((kind, path, absolute ? null : _workingDirectory));
    }
  }

  void _keepRelative(FileSystemEntity entity, {bool noted = false}) {
    if (entity.isAbsolute || _relative.length > _rawLimit || !_kept.add(entity.path)) {
      return;
    }
    final path = entity.path;
    _relative.add((path, noted ? _workingDirectory : null));
    _canLeaveDirectory |= _parent.hasMatch(path) || (_isWindows && _windowsRelative.hasMatch(path));
  }

  void _announce(String path) {
    final onFile = this.onFile;
    if (onFile == null || _announced.length >= _limit || _looked.contains(path) || _isOutside(path)) {
      return;
    }
    final normalized = _normalized(_workingDirectory, path);
    if (normalized != null && !_announced.contains(normalized) && isReadInScope(normalized, _roots)) {
      if (!onFile(normalized)) {
        return;
      }
      _announced.add(normalized);
    }
    if (_looked.length < _rawLimit) {
      _looked.add(path);
    }
  }

  bool _isOutside(String path) {
    if (_unnormalized.hasMatch(path)) {
      return false;
    }
    if (_isWindows) {
      if (!_windowsAbsolute.hasMatch(path)) {
        return false;
      }
      final normalized = path.replaceAll('/', r'\').toLowerCase();
      return !_windowsRoots.any(normalized.startsWith);
    }
    return path.startsWith('/') && !_roots.any(path.startsWith);
  }

  /// A second declaration in the same isolate reuses top-level files and links.
  void startFile(String file) {
    _reads.clear();
    _incomplete = false;
    if (file != _lastFile) {
      _lastFile = file;
      _kept.clear();
      _relative.clear();
      _noted.clear();
      _canLeaveDirectory = false;
    }
    resetDirectory();
  }

  /// The next file starts in the working directory of now.
  void resetDirectory() {
    _looked.clear();
    // No relative path leads anywhere once the test deleted it, but absolute
    // ones still need a directory to be resolved.
    _workingDirectory = _currentDirectory() ?? _roots.first;
  }

  /// Null once the test deleted it.
  String? _currentDirectory() {
    try {
      return _getDirectory().path;
    } on FileSystemException {
      return null;
    }
  }

  /// What was read since the last call, as absolute paths. When that is too
  /// much to tell, only what [isVisibleBelow] leaves out.
  ({List<(ReadKind, String)> reads, bool isComplete}) take() {
    final Set<(ReadKind, String)> inScope = {};
    for (final (ReadKind kind, String path, String? directory) in _reads) {
      final String base = directory ?? _workingDirectory;
      final String? normalized = _normalized(base, path);
      if (normalized != null && isReadInScope(normalized, _roots)) {
        inScope.add((kind, normalized));
      }
      for (final (ReadKind readKind, String resolved) in _behindSymlink(kind, base, path, normalized)) {
        if (isReadInScope(resolved, _roots)) {
          inScope.add((readKind, resolved));
        }
      }
    }
    // Changed below other overrides, nobody knows which reads came after it.
    final directory = _currentDirectory();
    _incomplete |= directory != null && directory != _workingDirectory;
    final complete = !_incomplete && _reads.length <= _rawLimit && inScope.length <= _limit;
    _reads.clear();
    _incomplete = false;
    resetDirectory();
    if (complete) {
      return (reads: inScope.toList(), isComplete: true);
    }
    final hidden = inScope.where((it) => !_roots.any((root) => isVisibleBelow(root, it.$2, isDirectory: true)));
    return (reads: hidden.take(_limit).toList(), isComplete: false);
  }

  /// Null for a path that no file can have, like `package:a/b.dart` on Windows.
  static String? _normalized(String directory, String path) {
    final String normalized;
    try {
      normalized = Uri.directory(directory).resolveUri(Uri.file(path)).toFilePath();
      // Uri throws errors for input that it does not take.
      // ignore: avoid_catching_errors
    } on ArgumentError {
      return null;
      // ignore: avoid_catching_errors
    } on UnsupportedError {
      return null;
    }
    final hasSlash = normalized.length > 1 && normalized.endsWith(Platform.pathSeparator);
    return hasSlash ? normalized.substring(0, normalized.length - 1) : normalized;
  }

  /// Where [path] leads when a symlink is before a `..` in it, plus the
  /// directories before `..` whose symlink target can change where it leads.
  /// The OS follows that symlink first, except on Windows, while [_normalized]
  /// drops it.
  Iterable<(ReadKind, String)> _behindSymlink(ReadKind kind, String directory, String path, String? normalized) {
    final String? up = Platform.isWindows ? null : _upToLastParent.stringMatch(path);
    if (up == null) {
      return const [];
    }
    final String full = up.startsWith('/') ? up : '$directory/$up';
    final String parent;
    try {
      parent = super.createDirectory(full).resolveSymbolicLinksSync();
    } on FileSystemException {
      return const [];
    }
    final String? target = _normalized(directory, '$parent${path.substring(up.length)}');
    final List<(ReadKind, String)> result = [if (target != null) (kind, target)];
    // Compare resolved parents so a symlink above the project (like /tmp) does
    // not look like a symlink before `..` in a plain path such as `test/../x`.
    final String? normalizedUp = _normalized(directory, up);
    String? resolvedNormalized;
    if (normalizedUp != null) {
      try {
        resolvedNormalized = super.createDirectory(normalizedUp).resolveSymbolicLinksSync();
      } on FileSystemException {
        resolvedNormalized = null;
      }
    }
    if (target == null || target == normalized || parent == resolvedNormalized) {
      // A symlink to a sibling directory resolves `dir/..` to the same parent
      // as normalized, yet retargeting it later changes where `dir/..` leads.
      if (full.endsWith('/..') && full.length > 3) {
        final String before = full.substring(0, full.length - 3);
        if (super.fseGetTypeSync(before, false) == FileSystemEntityType.link) {
          result.add((ReadKind.path, before));
        }
      }
      return result;
    }
    final List<String> segments = full.split('/');
    String current = '';
    bool hasSegment = false;
    for (int i = 0; i < segments.length; i++) {
      final String segment = segments[i];
      if (segment.isEmpty || segment == '.') {
        continue;
      }
      if (segment == '..') {
        if (hasSegment) {
          result.add((ReadKind.path, current));
        }
        if (i + 1 < segments.length) {
          try {
            current = super.createDirectory('$current/..').resolveSymbolicLinksSync();
          } on FileSystemException {
            break;
          }
          hasSegment = false;
        }
      } else {
        current = '$current/$segment';
        hasSegment = true;
      }
    }
    return result;
  }

  static final _upToLastParent = RegExp(r'^(.*/)?\.\.(?=/|$)');

  Directory _recording(Directory directory) => _RecordedDirectory(directory, _id);

  @override
  Directory createDirectory(String path) => _recording(super.createDirectory(path));

  @override
  Directory getCurrentDirectory() => _recording(_getDirectory());

  @override
  void setCurrentDirectory(String path) {
    _setDirectory(path);
    // '.' works in a deleted directory, though it has no path.
    resetDirectory();
    if (_relative.isEmpty) {
      return;
    }
    if (_relative.length > _rawLimit) {
      _incomplete = true;
      return;
    }

    // Most tests change into a temporary directory, then back to the project.
    final directory = _isWindows ? _workingDirectory.replaceAll('/', r'\').toLowerCase() : _workingDirectory;
    final roots = _isWindows ? _windowsRoots : _roots;
    final separator = _isWindows ? r'\' : '/';
    if (!roots.any((root) => directory == root || directory.startsWith('$root$separator'))) {
      final prefix = directory.endsWith(separator) ? directory : '$directory$separator';
      _incomplete |= _canLeaveDirectory || roots.any((root) => root.startsWith(prefix));
      return;
    }

    for (int i = _noted[_workingDirectory] ?? 0; i < _relative.length; i++) {
      final (path, notedIn) = _relative[i];
      if (notedIn != _workingDirectory) {
        note(ReadKind.path, path);
        _announce(path);
      }
    }
    _noted[_workingDirectory] = _relative.length;
  }

  @override
  File createFile(String path) {
    note(ReadKind.path, path);
    _announce(path);
    final file = super.createFile(path);
    _keepRelative(file, noted: true);
    return file;
  }

  @override
  Link createLink(String path) {
    note(ReadKind.path, path);
    final link = super.createLink(path);
    _keepRelative(link, noted: true);
    return link;
  }

  @override
  Future<FileStat> stat(String path) {
    note(ReadKind.path, path);
    return super.stat(path);
  }

  @override
  FileStat statSync(String path) {
    note(ReadKind.path, path);
    return super.statSync(path);
  }

  bool _isInScope(String path) {
    if (_isOutside(path)) {
      return false;
    }
    final String? normalized = _normalized(_workingDirectory, path);
    if (normalized != null && isReadInScope(normalized, _roots, isWindows: _isWindows)) {
      return true;
    }
    for (final (_, String resolved) in _behindSymlink(ReadKind.path, _workingDirectory, path, normalized)) {
      if (isReadInScope(resolved, _roots, isWindows: _isWindows)) {
        return true;
      }
    }
    return false;
  }

  void _noteIdentical(String path1, String path2) {
    // Content hashes can't tell whether two paths refer to the same file.
    if (_isInScope(path1) || _isInScope(path2)) {
      _incomplete = true;
    }
  }

  @override
  Future<bool> fseIdentical(String path1, String path2) {
    _noteIdentical(path1, path2);
    return super.fseIdentical(path1, path2);
  }

  @override
  bool fseIdenticalSync(String path1, String path2) {
    _noteIdentical(path1, path2);
    return super.fseIdenticalSync(path1, path2);
  }

  @override
  Future<FileSystemEntityType> fseGetType(String path, bool followLinks) {
    note(ReadKind.path, path);
    return super.fseGetType(path, followLinks);
  }

  @override
  FileSystemEntityType fseGetTypeSync(String path, bool followLinks) {
    note(ReadKind.path, path);
    return super.fseGetTypeSync(path, followLinks);
  }
}

class _RecordedDirectory implements Directory {
  _RecordedDirectory(this._directory, this._recorderId);

  final Directory _directory;
  final (int, int) _recorderId;

  /// Looked up in this isolate so sending the directory to another isolate does
  /// not carry the recorder (and its unsendable ports) with it.
  ReadRecorder? get _recorder => ReadRecorder._recorders[_recorderId]?.target;

  void _noteList(bool recursive) => _recorder?.note(recursive ? ReadKind.tree : ReadKind.list, path);

  FileSystemEntity _recording(FileSystemEntity entity) {
    final ReadRecorder? recorder = _recorder;
    if (recorder == null) {
      return entity;
    }
    if (entity is Directory) {
      return recorder._recording(entity);
    }
    recorder._keepRelative(entity);
    return entity;
  }

  @override
  Stream<FileSystemEntity> list({bool recursive = false, bool followLinks = true}) {
    _noteList(recursive);
    return _directory.list(recursive: recursive, followLinks: followLinks).map(_recording);
  }

  @override
  List<FileSystemEntity> listSync({bool recursive = false, bool followLinks = true}) {
    _noteList(recursive);
    return [
      for (final entity in _directory.listSync(recursive: recursive, followLinks: followLinks)) _recording(entity),
    ];
  }

  @override
  Future<bool> exists() {
    _recorder?.note(ReadKind.path, path);
    return _directory.exists();
  }

  @override
  bool existsSync() {
    _recorder?.note(ReadKind.path, path);
    return _directory.existsSync();
  }

  @override
  Future<FileStat> stat() => FileStat.stat(path);

  @override
  FileStat statSync() => FileStat.statSync(path);

  @override
  String get path => _directory.path;

  @override
  Uri get uri => _directory.uri;

  @override
  bool get isAbsolute => _directory.isAbsolute;

  @override
  Directory get absolute => Directory(_directory.absolute.path);

  @override
  Directory get parent => Directory(_directory.parent.path);

  @override
  Future<Directory> create({bool recursive = false}) async {
    await _directory.create(recursive: recursive);
    return this;
  }

  @override
  void createSync({bool recursive = false}) => _directory.createSync(recursive: recursive);

  @override
  Future<Directory> createTemp([String? prefix]) async => Directory((await _directory.createTemp(prefix)).path);

  @override
  Directory createTempSync([String? prefix]) => Directory(_directory.createTempSync(prefix).path);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    await _directory.delete(recursive: recursive);
    return this;
  }

  @override
  void deleteSync({bool recursive = false}) => _directory.deleteSync(recursive: recursive);

  @override
  Future<Directory> rename(String newPath) async => Directory((await _directory.rename(newPath)).path);

  @override
  Directory renameSync(String newPath) => Directory(_directory.renameSync(newPath).path);

  @override
  Future<String> resolveSymbolicLinks() {
    _recorder?.note(ReadKind.path, path);
    return _directory.resolveSymbolicLinks();
  }

  @override
  String resolveSymbolicLinksSync() {
    _recorder?.note(ReadKind.path, path);
    return _directory.resolveSymbolicLinksSync();
  }

  @override
  Stream<FileSystemEvent> watch({int events = FileSystemEvent.all, bool recursive = false}) =>
      _directory.watch(events: events, recursive: recursive);

  @override
  String toString() => _directory.toString();
}
