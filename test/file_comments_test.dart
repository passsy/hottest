import 'package:hottest/src/project/file_comments.dart';
import 'package:test/test.dart';

void main() {
  test('a file comment counts on a line of its own above the imports', () {
    for (final source in [
      '// hottest: parallel',
      "// Copyright\r\n\r\n  // hottest: parallel \r\nimport 'a.dart';",
      "/* Copyright\n */\n@Tags(['a'])\nlibrary;\n\n// hottest: parallel\nimport 'a.dart';",
    ]) {
      expect(FileComment.parallel.isIn(source), isTrue, reason: source);
      expect(FileComment.noSkipUnchanged.isIn(source), isFalse, reason: source);
    }
    for (final source in [
      '// Without // hottest: parallel it takes longer.',
      '// hottest: parallel-setup',
      "/*\n// hottest: parallel\n*/\nimport 'a.dart';",
      // The source of another test.
      "import 'a.dart';\nconst source = '''\n// hottest: parallel\n''';",
    ]) {
      expect(FileComment.parallel.isIn(source), isFalse, reason: source);
    }
    expect(FileComment.noSkipUnchanged.isIn('// hottest: no-skip-unchanged, it runs python'), isTrue);
  });
}
