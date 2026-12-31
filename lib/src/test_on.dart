import 'dart:io';

import 'package:test_api/backend.dart';
// backend.dart does not export it.
// ignore: implementation_imports
import 'package:test_api/src/backend/operating_system.dart';

/// Whether a test file runs on the Dart VM of this host,
/// by its `@TestOn` annotation, like `dart test` decides before it loads
/// the file. A browser-only file often imports libraries the VM can't
/// compile, so it must be left out before compiling.
bool runsOnThisVm(String? testOn) {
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
