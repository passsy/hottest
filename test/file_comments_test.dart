import 'package:hottest/src/project/file_comments.dart';
import 'package:test/test.dart';

void main() {
  test('a file comment counts on a line of its own', () {
    for (final source in ['// hottest: parallel', "import 'a.dart';\r\n  // hottest: parallel \r\nvoid main() {}"]) {
      expect(FileComment.parallel.isIn(source), isTrue, reason: source);
    }
    for (final source in [
      "final a = '// hottest: parallel';",
      '// Without // hottest: parallel it takes longer.',
      '// hottest: parallel-setup',
    ]) {
      expect(FileComment.parallel.isIn(source), isFalse, reason: source);
    }
  });
}
