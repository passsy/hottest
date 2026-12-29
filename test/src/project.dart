import 'dart:io';

import 'package:hottest/src/project/sdk.dart';

/// Resolves relative paths without changing the working directory of other test isolates.
final class Project extends IOOverrides {
  Project(this.root);
  final Directory root;

  @override
  Directory getCurrentDirectory() => root;

  @override
  File createFile(String path) => super.createFile(root.uri.resolveUri(Uri.file(path)).toFilePath());

  @override
  Directory createDirectory(String path) => super.createDirectory(root.uri.resolveUri(Uri.file(path)).toFilePath());
}

class FakeFlutter extends Sdk {
  FakeFlutter(String root) : super.flutter(Directory.current.uri.resolve(root).toFilePath());

  @override
  String get trackingFlag => '--track-widget-creation';
}
