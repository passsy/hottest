@TestOn('!windows')
library;

import 'dart:io';

import 'package:hottest/src/reads.dart';
import 'package:test/test.dart';

void main() {
  test('notes where the OS finds a path with .. behind a symlink', () {
    final root = _tempDirectory();
    Directory('$root/data/nested').createSync(recursive: true);
    Directory('$root/fixtures').createSync();
    Link('$root/fixtures/link').createSync('../data/nested');
    final reads = _readsOf(root, () => File('$root/fixtures/link/../missing.json').existsSync());
    expect(reads, contains((ReadKind.path, '$root/data/missing.json')));
  });

  test('notes a directory whose symlinks are resolved', () async {
    final root = _tempDirectory();
    final recorder = ReadRecorder([root]);
    await IOOverrides.runWithIOOverrides(() => Directory(root).resolveSymbolicLinks(), recorder);
    expect(recorder.take().reads, [(ReadKind.path, root)]);
    expect(_readsOf(root, () => Directory(root).resolveSymbolicLinksSync()), [(ReadKind.path, root)]);
  });
}

List<(ReadKind, String)> _readsOf(String root, void Function() body) {
  final recorder = ReadRecorder([root]);
  IOOverrides.runWithIOOverrides(body, recorder);
  return recorder.take().reads;
}

String _tempDirectory() {
  final directory = Directory.systemTemp.createTempSync('hottest_reads_');
  addTearDown(() => directory.deleteSync(recursive: true));
  return directory.resolveSymbolicLinksSync();
}
