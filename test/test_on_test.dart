import 'package:hottest/src/test_on.dart';
import 'package:test/test.dart';

void main() {
  test('runs files without @TestOn', () {
    expect(runsOnThisVm(null), isTrue);
  });

  test('leaves out browser only files', () {
    expect(runsOnThisVm('browser'), isFalse);
    expect(runsOnThisVm('js'), isFalse);
    expect(runsOnThisVm('chrome || firefox'), isFalse);
  });

  test('runs files for the vm or this host', () {
    expect(runsOnThisVm('vm'), isTrue);
    expect(runsOnThisVm('!browser'), isTrue);
    expect(runsOnThisVm('mac-os || linux || windows'), isTrue);
  });

  test('leaves the decision to the worker for an invalid selector', () {
    expect(runsOnThisVm('((('), isTrue);
  });
}
