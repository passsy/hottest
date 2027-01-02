import 'dart:convert';
import 'dart:io';

/// What a test file says about itself in a comment above its imports, like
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

  /// Only above the first import, like `// @dart=3.0`. Further down, it can be
  /// part of a string, like the source of another test.
  bool isIn(String source) {
    if (!source.contains(text)) {
      // Most files have none.
      return false;
    }
    bool isInBlock = false;
    for (final line in LineSplitter.split(source).map((it) => it.trim())) {
      if (isInBlock || line.startsWith('/*')) {
        isInBlock = !line.contains('*/');
      } else if (line.startsWith(_directive)) {
        return false;
      } else if (line.startsWith(_line)) {
        return true;
      }
    }
    return false;
  }

  static final _directive = RegExp(r'(import|export|part)\b');

  RegExp get _line => RegExp('$text(?![\\w-])');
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
