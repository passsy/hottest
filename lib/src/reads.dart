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
  ReadRecorder(this._roots, {bool? isWindows})
    : _isWindows = isWindows ?? Platform.isWindows,
      _windowsRoots = (isWindows ?? Platform.isWindows)
          ? [for (final root in _roots) root.replaceAll('/', r'\').toLowerCase()]
          : const [] {
    _ofIsolate = this;
    resetDirectory();
  }

  // Sending a Directory to another isolate must leave the recorder here.
  static ReadRecorder? _ofIsolate;
  final List<String> _roots;
  final bool _isWindows;
  final List<String> _windowsRoots;
  final Set<(ReadKind, String)> _reads = {};

  /// The working directories since [resetDirectory] or [take]. A relative path belongs
  /// to the one at the time of the read, which nothing tells.
  final Set<String> _workingDirectories = {};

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

  static final _home = RegExp('^/home/[^/]+');
  final Set<String> _missingHomes = {};

  static final _windowsAbsolute = RegExp(r'^[a-zA-Z]:[/\\]');
  static final _unnormalized = RegExp(r'(^|[/\\])\.{1,2}($|[/\\])|[/\\]{2}');

  // Watch can still use a partial observation. A saved pass cannot.
  bool canReuse = true;
  static final _parent = RegExp(r'(^|[/\\])\.\.($|[/\\])');

  void note(ReadKind kind, String path, {bool regularFile = false}) {
    final isOutside = _isOutside(path);
    if (!isOutside && (!regularFile || _parent.hasMatch(path) || path.isEmpty)) {
      canReuse = false;
    }
    canReuse = canReuse && !_leadsInside(path);
    if (isOutside) {
      return;
    }
    // Tests that work in a temp directory can make thousands of those.
    if (_reads.length <= _rawLimit) {
      _reads.add((kind, path));
    }
  }

  void _unsupported(String path) {
    canReuse = canReuse && _isOutside(path) && !_leadsInside(path);
  }

  /// Whether an absolute [path] that is not below a root as text can still lead
  /// into one: over a symlink, in another case or with repeated separators.
  ///
  /// Asks the disk each time, as a test can put a symlink where it had a file.
  bool _leadsInside(String path) {
    // A trailing separator makes even a no-follow lookup follow the link.
    var end = path.length;
    while (end > 1 && (path[end - 1] == '/' || (_isWindows && path[end - 1] == r'\'))) {
      if (_isWindows && end == 3 && _windowsAbsolute.hasMatch(path)) {
        break;
      }
      end--;
    }
    File file = super.createFile(path.substring(0, end));
    if (!file.isAbsolute || _isBelowRoot(path)) {
      return false;
    }
    // The macOS automounter makes every miss under /home slow, and tests
    // cannot create a missing home there.
    if (Platform.isMacOS) {
      final home = _home.stringMatch(path);
      if (home != null) {
        if (_missingHomes.contains(home)) {
          return false;
        }
        if (super.fseGetTypeSync(home, false) == FileSystemEntityType.notFound) {
          _missingHomes.add(home);
          return false;
        }
      }
    }
    while (true) {
      try {
        return !_isOutside(file.resolveSymbolicLinksSync());
      } on FileSystemException {
        // A symlink to nothing yet, which can be a file of the project later.
        if (super.fseGetTypeSync(file.path, false) == FileSystemEntityType.link) {
          return true;
        }
      }
      final parent = super.createFile(FileSystemEntity.parentOf(file.path));
      if (parent.path == file.path) {
        return false;
      }
      file = parent;
    }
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
    return (_isWindows ? _windowsAbsolute.hasMatch(path) : path.startsWith('/')) && !_isBelowRoot(path);
  }

  bool _isBelowRoot(String path) {
    if (_isWindows) {
      final normalized = path.replaceAll('/', r'\').toLowerCase();
      return _windowsRoots.any((root) => normalized == root || normalized.startsWith('$root\\'));
    }
    return _roots.any((root) => path == root || path.startsWith('$root/'));
  }

  /// The next file starts in the working directory of now.
  void resetDirectory() {
    _looked.clear();
    try {
      _workingDirectory = super.getCurrentDirectory().path;
    } on FileSystemException {
      canReuse = false;
      _workingDirectory = _roots.first;
    }
    _workingDirectories
      ..clear()
      ..add(_workingDirectory);
  }

  /// What was read since the last call, as absolute paths. When that is too
  /// much to tell, only what [isVisibleBelow] leaves out.
  ({List<(ReadKind, String)> reads, bool isComplete}) take() {
    final reads = [..._reads];
    _reads.clear();
    final inScope = {
      for (final (kind, path) in reads)
        for (final directory in _workingDirectories)
          for (final it in {_normalized(directory, path), _behindSymlink(directory, path)})
            if (it != null && isReadInScope(it, _roots)) (kind, it),
    };
    resetDirectory();
    if (reads.length <= _rawLimit && inScope.length <= _limit) {
      return (reads: inScope.toList(), isComplete: true);
    }
    final hidden = inScope.where((it) => !_roots.any((root) => isVisibleBelow(root, it.$2, isDirectory: true)));
    return (reads: hidden.take(_limit).toList(), isComplete: false);
  }

  /// Null for a path that no file can have, like `package:a/b.dart` on Windows.
  String? _normalized(String directory, String path) {
    final String normalized;
    try {
      normalized = Uri.directory(directory).resolveUri(Uri.file(path)).toFilePath();
      // Uri throws errors for input that it does not take.
      // ignore: avoid_catching_errors
    } on ArgumentError {
      canReuse = false;
      return null;
      // ignore: avoid_catching_errors
    } on UnsupportedError {
      canReuse = false;
      return null;
    }
    final hasSlash = normalized.length > 1 && normalized.endsWith(Platform.pathSeparator);
    return hasSlash ? normalized.substring(0, normalized.length - 1) : normalized;
  }

  /// Where [path] leads when a symlink is before a `..` in it. The OS follows
  /// that symlink first, except on Windows, while [_normalized] drops it.
  String? _behindSymlink(String directory, String path) {
    final up = Platform.isWindows ? null : _upToLastParent.stringMatch(path);
    if (up == null) {
      return null;
    }
    try {
      final parent = super.createDirectory(up.startsWith('/') ? up : '$directory/$up').resolveSymbolicLinksSync();
      return _normalized(directory, '$parent${path.substring(up.length)}');
    } on FileSystemException {
      return null;
    }
  }

  static final _upToLastParent = RegExp(r'^(.*/)?\.\.(?=/|$)');

  Directory _recording(Directory directory) => _RecordedDirectory(directory);

  @override
  Directory createDirectory(String path) => _recording(super.createDirectory(path));

  @override
  Directory getCurrentDirectory() => _recording(super.getCurrentDirectory());

  @override
  void setCurrentDirectory(String path) {
    super.setCurrentDirectory(path);
    _looked.clear();
    canReuse = false;
    _workingDirectories.add(_workingDirectory = super.getCurrentDirectory().path);
  }

  @override
  File createFile(String path) {
    note(ReadKind.path, path, regularFile: true);
    _announce(path);
    return super.createFile(path);
  }

  @override
  Link createLink(String path) {
    note(ReadKind.path, path);
    return super.createLink(path);
  }

  @override
  Future<bool> fseIdentical(String path1, String path2) {
    _unsupported(path1);
    _unsupported(path2);
    return super.fseIdentical(path1, path2);
  }

  @override
  bool fseIdenticalSync(String path1, String path2) {
    _unsupported(path1);
    _unsupported(path2);
    return super.fseIdenticalSync(path1, path2);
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
  _RecordedDirectory(this._directory);

  final Directory _directory;
  ReadRecorder? get _recorder => ReadRecorder._ofIsolate;

  // Access to a path (for example File.parent.path) is harmless. Directory
  // operations can depend on more than the bytes of a known file.
  Directory get _io {
    _recorder?._unsupported(path);
    return _directory;
  }

  void _noteList(bool recursive) => _recorder?.note(recursive ? ReadKind.tree : ReadKind.list, path);

  FileSystemEntity _recording(FileSystemEntity entity) {
    // The SDK makes the files of a listing without telling the recorder.
    _recorder?._unsupported(entity.path);
    return entity is Directory ? _RecordedDirectory(entity) : entity;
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
    await _io.create(recursive: recursive);
    return this;
  }

  @override
  void createSync({bool recursive = false}) => _io.createSync(recursive: recursive);

  @override
  Future<Directory> createTemp([String? prefix]) async => Directory((await _io.createTemp(prefix)).path);

  @override
  Directory createTempSync([String? prefix]) => Directory(_io.createTempSync(prefix).path);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    await _io.delete(recursive: recursive);
    return this;
  }

  @override
  void deleteSync({bool recursive = false}) => _io.deleteSync(recursive: recursive);

  @override
  Future<Directory> rename(String newPath) async {
    _recorder?._unsupported(newPath);
    return Directory((await _io.rename(newPath)).path);
  }

  @override
  Directory renameSync(String newPath) {
    _recorder?._unsupported(newPath);
    return Directory(_io.renameSync(newPath).path);
  }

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
      _io.watch(events: events, recursive: recursive);

  @override
  String toString() => _directory.toString();
}
