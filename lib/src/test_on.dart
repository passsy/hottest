import 'dart:io';

import 'package:test_api/backend.dart';
// backend.dart does not export it.
// ignore: implementation_imports
import 'package:test_api/src/backend/operating_system.dart';

final _testOn = RegExp(r'''^\s*@(?:[\w$]+\.)?TestOn\(\s*(['"])([^$\r\n]+?)\1\s*\)''', multiLine: true);

/// The platform selector from a test file's `@TestOn` annotation.
String? testOnSelector(String source) => _testOn.firstMatch(source)?.group(2);

/// Whether a test file with [source] runs on the Dart VM of this host,
/// by its `@TestOn` annotation, like `dart test` decides before it loads
/// the file. A browser-only file often imports libraries the VM can't
/// compile, so it must be left out before compiling.
bool runsOnThisVm(String source) {
  final testOn = testOnSelector(source);
  if (testOn == null) {
    return true;
  }
  final PlatformSelector selector;
  try {
    selector = PlatformSelector.parse(testOn);
  } on FormatException {
    // The worker reports it when it declares the file.
    return true;
  }
  return selector.evaluate(SuitePlatform(Runtime.vm, os: OperatingSystem.findByIoName(Platform.operatingSystem)));
}
