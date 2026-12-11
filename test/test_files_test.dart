import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/project/test_files.dart';
import 'package:test/test.dart';

void main() {
  test('names test/ files as before', () {
    expect(projectPath('test'), 'test');
    expect(projectPath('test/'), 'test');
    expect(projectPath('test/a_test.dart'), 'test/a_test.dart');
    expect(projectPath('./test/widgets/'), 'test/widgets');
  });

  test('takes test files and folders outside test/, like flutter test', () {
    expect(projectPath('e2e'), 'e2e');
    expect(projectPath('e2e/'), 'e2e');
    expect(projectPath('./e2e/flows/a_test.dart'), 'e2e/flows/a_test.dart');
    expect(projectPath('tool//b_test.dart'), 'tool/b_test.dart');
  });

  test('refuses a path outside the project', () {
    for (final path in ['/tmp/a_test.dart', '../other/test', 'test/../../a_test.dart', 'C:/project/test']) {
      expect(
        () => projectPath(path),
        throwsA(isA<UsageException>().having((it) => it.message, 'message', contains('not in the project'))),
        reason: path,
      );
    }
  });

  test('refuses the whole project, which holds build output and packages too', () {
    for (final path in ['.', './']) {
      expect(
        () => projectPath(path),
        throwsA(isA<UsageException>().having((it) => it.message, 'message', contains('whole project'))),
        reason: path,
      );
    }
  });
}
