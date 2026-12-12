import 'package:hottest/src/cli/options.dart';
import 'package:test/test.dart';

void main() {
  test('--isolation is test by default, file on request, and rejects anything else', () {
    expect(Options.parse([]).isolation, Isolation.test);
    expect(Options.parse(['--isolation=test']).isolation, Isolation.test);
    expect(Options.parse(['--isolation=file']).isolation, Isolation.file);
    expect(() => Options.parse(['--isolation=none']), throwsA(isA<UsageException>()));
  });

  test('the flags before --isolation still work', () {
    expect(Options.parse(['--isolate-files']).isolation, Isolation.file);
    expect(Options.parse(['--no-isolate-tests']).isolation, Isolation.file);
    expect(Options.parse(['--isolate-tests']).isolation, Isolation.test);
  });
}
