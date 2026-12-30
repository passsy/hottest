import 'package:hottest/src/compile/entry.dart';
import 'package:hottest/src/test_on.dart';
import 'package:test/test.dart';

void main() {
  test('runs files without @TestOn', () {
    expect(runsOnThisVm("import 'package:test/test.dart';"), isTrue);
  });

  test('leaves out browser only files', () {
    expect(runsOnThisVm("@TestOn('browser')\nlibrary;\n"), isFalse);
    expect(runsOnThisVm('@TestOn("js")\n'), isFalse);
    expect(runsOnThisVm("@TestOn('chrome || firefox')\n"), isFalse);
    expect(runsOnThisVm("@t.TestOn('browser')\n"), isFalse);
  });

  test('runs files for the vm or this host', () {
    expect(runsOnThisVm("@TestOn('vm')\n"), isTrue);
    expect(runsOnThisVm("@TestOn('!browser')\n"), isTrue);
    expect(runsOnThisVm("@TestOn('mac-os || linux || windows')\n"), isTrue);
  });

  test('leaves the decision to the worker for an invalid selector', () {
    expect(runsOnThisVm("@TestOn('(((')\n"), isTrue);
  });

  test('ignores selectors containing a dollar sign', () {
    expect(testOnSelector(r"@TestOn('$kPlatform')"), isNull);
    expect(testOnSelector(r"@t.TestOn('$kPlatform')"), isNull);
  });

  test('passes the selector to the worker without the import prefix', () {
    expect(declareArguments("@TestOn('vm')\nlibrary;\n"), ', testOn: "vm"');
    expect(declareArguments("@t.TestOn('vm')\nlibrary;\n"), ', testOn: "vm"');
  });
}
