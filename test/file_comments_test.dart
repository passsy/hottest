import 'package:hottest/src/project/file_comments.dart';
import 'package:test/test.dart';

void main() {
  const import = "import 'a.dart';";

  test('a file is parallel with the comment at its top, below other line comments only', () {
    for (final source in [
      '// hottest: parallel',
      '// Copyright\r\n\r\n  // hottest: parallel \r\n$import',
      "// hottest: no-skip-unchanged\n// hottest: parallel\n@Tags(['a'])\nlibrary;",
    ]) {
      expect(FileComment.parallel.isIn(source), isTrue, reason: source);
    }
    for (final source in [
      '// Without // hottest: parallel it takes longer.\n$import',
      '// hottest: parallel-setup\n$import',
      '/// // hottest: parallel\n$import',
      '/*\n/* Copyright */\n// hottest: parallel\n*/\n$import',
      "@Skip('''\n// hottest: parallel\n''')\nlibrary;",
      "library; $import\nconst source = '''\n// hottest: parallel\n''';",
    ]) {
      expect(FileComment.parallel.isIn(source), isFalse, reason: source);
    }
  });

  test('a file is not skipped with the comment on any line of its own', () {
    for (final source in [
      '// hottest: no-skip-unchanged, it runs python\n$import',
      '/* Copyright */\n$import\n\n  // hottest: no-skip-unchanged\nvoid main() {}',
    ]) {
      expect(FileComment.noSkipUnchanged.isIn(source), isTrue, reason: source);
      expect(FileComment.parallel.isIn(source), isFalse, reason: source);
    }
    expect(FileComment.noSkipUnchanged.isIn('$import // hottest: no-skip-unchanged'), isFalse);
  });
}
