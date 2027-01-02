import 'dart:convert';
import 'dart:io';

/// What a test file says about itself in a comment at its top, like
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

  /// Nothing but whitespace can be before the comment on its line.
  ///
  /// [parallel] only counts at the top, below nothing but other `//` comments.
  /// Anywhere else it can be part of a string or a block comment, and would
  /// split a file that never asked for it. So only the top of a file is read.
  /// [noSkipUnchanged] counts on any line, as one in a string only causes a
  /// needless run.
  bool isIn(String source) {
    final lines = LineSplitter.split(source).map((it) => it.trimLeft());
    return switch (this) {
      parallel => lines.takeWhile((it) => it.isEmpty || it.startsWith('//')).any(_startsLine),
      // Most files have none.
      noSkipUnchanged => source.contains(text) && lines.any(_startsLine),
    };
  }

  /// Not when a longer word follows, like `parallel-setup`.
  bool _startsLine(String line) => line.startsWith(text) && !line.startsWith(RegExp(r'[\w-]'), text.length);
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
