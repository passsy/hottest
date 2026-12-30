import 'package:test/test.dart';

import 'src/e2e.dart';

void main() {
  test('--tags and --exclude-tags select the tests of a Dart project', () async {
    final fixture = await Fixture.dart('hottest_tags_');
    addTearDown(fixture.dispose);
    fixture
      ..write('test/mixed_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('fast', () {});
  test('slow', () {}, tags: 'slow');
}
''')
      ..write('test/file_test.dart', '''
@Tags(['slow'])
library;

import 'package:test/test.dart';

void main() => test('slow file', () {});
''');

    final included = await fixture.run(['--tags=slow']);
    expect(included.tests, {'slow': passed, 'slow file': passed}, reason: included.combined);
    final excluded = await fixture.run(['--exclude-tags=slow']);
    expect(excluded.tests, {'fast': passed}, reason: excluded.combined);
  });
}
