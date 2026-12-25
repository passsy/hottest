import 'package:hottest/src/reads.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:test/test.dart';

void main() {
  test('names the directory of a file only when all its readers list that', () {
    final reads = FileReads(['/app']);
    void add(String source, {String? path, String? list, String? tree}) => reads.add({
      'source': source,
      'declaring': false,
      ReadKind.path.name: [?path],
      ReadKind.list.name: [?list],
      ReadKind.tree.name: [?tree],
    });

    // A recursive copy lists the directory and opens each file.
    add('copy_test.dart', path: '/app/vault/a.txt', tree: '/app/vault');
    expect(reads.listedDirectoryOf('/app/vault/a.txt'), '/app/vault');
    expect(reads.listedDirectoryOf('/app/vault/deep/b.txt'), '/app/vault');

    add('name_test.dart', path: '/app/vault/a.txt');
    expect(reads.listedDirectoryOf('/app/vault/a.txt'), isNull);

    add('list_test.dart', list: '/app/other');
    expect(reads.listedDirectoryOf('/app/other/a.txt'), '/app/other');
    expect(reads.listedDirectoryOf('/app/other/deep/a.txt'), isNull);

    add('root_test.dart', tree: '/app');
    expect(reads.listedDirectoryOf('/app/pubspec.lock'), isNull);
  }, testOn: 'posix');
}
