import 'dart:io';

/// What a test file says about itself in a comment on a line of its own, like
/// `// hottest: parallel`. One that changes a flag for the file is named like
/// the flag.
enum FileComment {
  /// Its tests and their setup can run on several workers at once.
  parallel('parallel'),

  /// `--skip-unchanged` does not skip it.
  noSkipUnchanged('no-skip-unchanged');

  const FileComment(this._name);

  final String _name;

  String get text => '// hottest: $_name';

  bool isIn(String source) =>
      // Most files have none.
      source.contains(text) && RegExp('^[ \t]*$text(?![\\w-])', multiLine: true).hasMatch(source);
}

/// Whether [file], which was parallel before it compiled, still is. In between,
/// the compiler can have read a version whose setup must not run twice.
bool isStillParallel(String file) {
  try {
    return FileComment.parallel.isIn(File(file).readAsStringSync());
  } on FileSystemException {
    return false;
  }
}
