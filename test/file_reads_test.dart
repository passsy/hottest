import 'dart:io';

import 'package:hottest/src/reads.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:test/test.dart';

void main() {
  final root = Platform.isWindows ? r'C:\app' : '/app';
  String p(String relative) =>
      relative.isEmpty ? root : '$root${Platform.pathSeparator}${relative.replaceAll('/', Platform.pathSeparator)}';

  void addRead(FileReads reads, String source, {String? path, String? list, String? tree}) => reads.add({
    'source': source,
    'declaring': false,
    ReadKind.path.name: [?path],
    ReadKind.list.name: [?list],
    ReadKind.tree.name: [?tree],
  });

  test('names the directory of a file only when all its readers list that', () {
    final reads = FileReads([root]);
    String? listed(String relative, {bool isStructural = false, bool isDirectory = false}) =>
        reads.listedDirectoryOf(p(relative), isStructural: isStructural, isDirectory: isDirectory);

    // A recursive copy lists the directory and opens each file.
    addRead(reads, 'copy_test.dart', path: p('vault/a.txt'), tree: p('vault'));
    expect(listed('vault/a.txt'), p('vault'));
    expect(listed('vault/deep/b.txt'), p('vault'));
    // Deleted regular files are reported as structural + directory.
    expect(listed('vault/deep/b.txt', isStructural: true, isDirectory: true), p('vault'));
    expect(listed('vault/deep', isStructural: true, isDirectory: true), p('vault'));

    addRead(reads, 'name_test.dart', path: p('vault/a.txt'));
    expect(listed('vault/a.txt'), isNull);

    // Mixed listing depths without a single shared listed directory fall back to the file.
    addRead(reads, 'outer_test.dart', path: p('mixed/sub/a.txt'), tree: p('mixed'));
    addRead(reads, 'inner_test.dart', path: p('mixed/sub/a.txt'), list: p('mixed/sub'));
    expect(listed('mixed/sub/a.txt'), isNull);

    addRead(reads, 'list_test.dart', list: p('other'));
    expect(listed('other/a.txt'), p('other'));
    expect(listed('other/a.txt', isStructural: true, isDirectory: true), p('other'));
    expect(listed('other/.env'), p('other'));
    expect(listed('other/deep/a.txt'), isNull);

    addRead(reads, 'root_test.dart', tree: root);
    expect(listed('pubspec.lock'), isNull);
  });

  test('respects hidden directory visibility for recursive listings', () {
    final reads = FileReads([root]);
    String? listed(String relative, {bool isStructural = false, bool isDirectory = false}) =>
        reads.listedDirectoryOf(p(relative), isStructural: isStructural, isDirectory: isDirectory);

    // Explicit read in a hidden folder is not attributed to the enclosing tree listing.
    addRead(reads, 'tree_test.dart', path: p('fixtures/.tool/config.json'), tree: p('fixtures'));
    expect(listed('fixtures/.tool/config.json'), isNull);

    // Structural change to a hidden folder listed directly is not attributed to an ancestor tree.
    addRead(reads, 'hidden_test.dart', list: p('fixtures/.hidden'));
    expect(listed('fixtures/.hidden', isStructural: true, isDirectory: true), isNull);
  });

  test('keeps the changed path when structural changes affect direct or descendant readers', () {
    final reads = FileReads([root]);
    String? listed(String relative, {bool isStructural = false, bool isDirectory = false}) =>
        reads.listedDirectoryOf(p(relative), isStructural: isStructural, isDirectory: isDirectory);

    addRead(reads, 'list_test.dart', list: p('fixtures'));
    addRead(reads, 'name_test.dart', path: p('fixtures/data/input.json'));
    expect(listed('fixtures/data', isStructural: true, isDirectory: true), isNull);

    // A direct listing on the changed directory itself must also be covered.
    addRead(reads, 'sub_test.dart', list: p('fixtures/sub'));
    expect(listed('fixtures/sub', isStructural: true, isDirectory: true), isNull);

    // When the same test lists the parent recursively and reads descendants, collapse still works.
    addRead(reads, 'copy_test.dart', path: p('copy/data/input.json'), tree: p('copy'));
    expect(listed('copy/data', isStructural: true, isDirectory: true), p('copy'));
  });

  test('resolves symlinks consistently with readersOf', () {
    final temp = Directory.systemTemp.createTempSync('hottest_file_reads_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final tempRoot = temp.resolveSymbolicLinksSync();
    File('$tempRoot/one/data.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('1');
    Link('$tempRoot/fixtures/link').createSync('../one', recursive: true);

    // Real-path direct reader prevents collapsing a symlink-path change.
    final reads = FileReads([tempRoot]);
    addRead(reads, 'real_test.dart', path: '$tempRoot/one/data.txt');
    addRead(reads, 'link_test.dart', list: '$tempRoot/fixtures/link');
    expect(
      reads.listedDirectoryOf('$tempRoot/fixtures/link/data.txt', isStructural: false, isDirectory: false),
      isNull,
    );

    // Real-path tree lister still matches a change reported via the symlink path.
    final resolvedOnly = FileReads([tempRoot]);
    addRead(resolvedOnly, 'copy_test.dart', path: '$tempRoot/one/data.txt', tree: '$tempRoot/one');
    expect(
      resolvedOnly.listedDirectoryOf('$tempRoot/fixtures/link/data.txt', isStructural: false, isDirectory: false),
      '$tempRoot/one',
    );
  }, testOn: '!windows');
}
