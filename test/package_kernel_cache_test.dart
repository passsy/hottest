import 'dart:io';

import 'package:hottest/src/compile/package_kernel_cache.dart';
import 'package:hottest/src/windows_resources.dart';
import 'package:test/test.dart';

void main() {
  test('a depfile lists the inputs after the output, a space in a path escaped', () {
    final dir = Directory.systemTemp.createTempSync('hottest_depfile_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final depfile = File('${dir.path}/program.dill.d')
      ..writeAsStringSync(
        r'/out/program.dill: /a/lib/a.dart /my\ app/lib/b.dart /c/lib/c.dart'
        '\n',
      );

    expect(depfileInputs(depfile), ['/a/lib/a.dart', '/my app/lib/b.dart', '/c/lib/c.dart']);
  });

  test('a backslash escapes a backslash, so the next space separates', () {
    final dir = Directory.systemTemp.createTempSync('hottest_depfile_test');
    addTearDown(() => dir.deleteSync(recursive: true));
    final depfile = File('${dir.path}/program.dill.d')
      ..writeAsStringSync(r'/out/program.dill: /a/stem\\ /b/lib/b.dart C:\\src\\c.dart');

    expect(depfileInputs(depfile), [r'/a/stem\', '/b/lib/b.dart', r'C:\src\c.dart']);
  });

  test('runs a Windows process detached at below-normal priority and returns output and exit code', () async {
    final result = await runWindowsLowPriorityProcess('cmd', ['/c', 'echo hello && exit /b 7']);
    expect(result.exitCode, 7);
    expect((result.stdout as String).trim(), 'hello');
  }, testOn: 'windows');

  test('waits for a Windows process handle to exit', () async {
    final child = await Process.start('cmd', ['/c', 'ping -n 2 127.0.0.1 >nul']);
    final watch = Stopwatch()..start();
    await waitForWindowsProcessExit(child.pid);
    expect(await child.exitCode, 0);
    expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(200));
  }, testOn: 'windows');
}
