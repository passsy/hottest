@TestOn('!windows')
library;

import 'dart:io';
import 'dart:isolate';

import 'package:hottest/src/reads.dart';
import 'package:hottest/src/run/file_reads.dart';
import 'package:test/test.dart';

void main() {
  test('notes where the OS finds a path with .. behind a symlink and the symlink itself', () {
    final String root = _tempDirectory();
    Directory('$root/data/nested').createSync(recursive: true);
    Directory('$root/fixtures/plain').createSync(recursive: true);
    Directory('$root/fixtures/child').createSync();
    Link('$root/fixtures/link').createSync('../data/nested');
    Link('$root/fixtures/same_parent').createSync('child');

    final List<(ReadKind, String)> reads = _readsOf(root, () {
      File('$root/fixtures/link/../missing.json').existsSync();
    });
    expect(reads, contains((ReadKind.path, '$root/data/missing.json')));
    expect(reads, contains((ReadKind.path, '$root/fixtures/link')));

    // A symlink to a child in the same directory resolves to the same parent,
    // but retargeting it later still changes where `..` leads.
    final List<(ReadKind, String)> sameParent = _readsOf(root, () {
      File('$root/fixtures/same_parent/../missing.json').existsSync();
    });
    expect(sameParent, contains((ReadKind.path, '$root/fixtures/same_parent')));

    // Plain directories before `..` must not be noted, even behind a symlinked root.
    final String alias = _tempDirectory();
    Link('$alias/proj').createSync(root);
    final ReadRecorder aliasRecorder = ReadRecorder(['$alias/proj', root]);
    IOOverrides.runWithIOOverrides(() {
      File('$alias/proj/fixtures/plain/../missing.json').existsSync();
    }, aliasRecorder);
    final List<(ReadKind, String)> plainReads = aliasRecorder.take().reads;
    expect(plainReads, isNot(contains((ReadKind.path, '$alias/proj/fixtures/plain'))));
    expect(plainReads, isNot(contains((ReadKind.path, '$root/fixtures/plain'))));
  });

  test('marks reads incomplete for identical and identicalSync in scope, not outside', () async {
    final String root = _tempDirectory();
    final String outside = _tempDirectory();
    final File a = File('$root/a')..createSync();
    final File b = File('$root/b')..createSync();
    final File extA = File('$outside/a')..createSync();
    final File extB = File('$outside/b')..createSync();
    final ReadRecorder recorder = ReadRecorder([root]);
    await IOOverrides.runWithIOOverrides(() async {
      expect(await FileSystemEntity.identical(a.path, b.path), isFalse);
      final ({List<(ReadKind, String)> reads, bool isComplete}) bothAsync = recorder.take();
      expect(bothAsync.isComplete, isFalse);
      expect(bothAsync.reads, isEmpty);

      expect(FileSystemEntity.identicalSync(a.path, b.path), isFalse);
      final ({List<(ReadKind, String)> reads, bool isComplete}) bothSync = recorder.take();
      expect(bothSync.isComplete, isFalse);
      expect(bothSync.reads, isEmpty);

      expect(await FileSystemEntity.identical(a.path, extA.path), isFalse);
      expect(recorder.take().isComplete, isFalse);
      expect(FileSystemEntity.identicalSync(extA.path, b.path), isFalse);
      expect(recorder.take().isComplete, isFalse);

      expect(await FileSystemEntity.identical(extA.path, extB.path), isFalse);
      expect(recorder.take().isComplete, isTrue);
      expect(FileSystemEntity.identicalSync(extA.path, extB.path), isFalse);
      expect(recorder.take().isComplete, isTrue);
    }, recorder);
  });

  test('sends recorded directories to another isolate without carrying the recorder', () async {
    final String root = _tempDirectory();
    File('$root/item.txt').writeAsStringSync('ok');
    final ReadRecorder recorder = _recorderWithPort(root);
    final ReadRecorder otherRecorder = ReadRecorder([root]);

    await IOOverrides.runWithIOOverrides(() async {
      final Directory current = Directory.current;
      final Directory dir = Directory(root);
      final Directory toCreate = Directory('$root/created');
      final _DirectoryBox box = _DirectoryBox(dir);

      expect(await _existsInIsolate(current), isTrue);

      final ({
        bool exists,
        int syncCount,
        int asyncCount,
        String parentPath,
        String absolutePath,
        bool renamedExists,
        bool boxExists,
      })
      result = await _exerciseDirectoryInIsolate(dir, toCreate, '$root/moved', box);
      expect(result.exists, isTrue);
      expect(result.syncCount, greaterThanOrEqualTo(1));
      expect(result.asyncCount, greaterThanOrEqualTo(1));
      expect(result.parentPath, Directory(root).parent.path);
      expect(result.absolutePath, Directory(root).absolute.path);
      expect(result.renamedExists, isTrue);
      expect(result.boxExists, isTrue);

      // Nothing ran in this isolate yet, so nothing was recorded from the other isolate.
      expect(recorder.take().reads, isEmpty);

      // Recording in this isolate stays the same, including below zone IOOverrides.
      IOOverrides.runZoned(() {
        expect(dir.existsSync(), isTrue);
      });
      expect(recorder.take().reads, contains((ReadKind.path, root)));
      expect(otherRecorder.take().reads, isEmpty);

      // A second recorder in the same isolate records independently.
      final Directory otherDir = otherRecorder.createDirectory(root);
      expect(otherDir.existsSync(), isTrue);
      expect(otherRecorder.take().reads, contains((ReadKind.path, root)));
      expect(recorder.take().reads, isEmpty);
    }, recorder);
  });

  test('notes a directory whose symlinks are resolved', () async {
    final root = _tempDirectory();
    final recorder = ReadRecorder([root]);
    await IOOverrides.runWithIOOverrides(() => Directory(root).resolveSymbolicLinks(), recorder);
    expect(recorder.take().reads, [(ReadKind.path, root)]);
    expect(_readsOf(root, () => Directory(root).resolveSymbolicLinksSync()), [(ReadKind.path, root)]);
  });

  test('a test can name files after it deleted its working directory', () {
    final root = _tempDirectory();
    final gone = Directory('$root/gone')..createSync();
    final named = <String>[];
    final recorder = ReadRecorder([root], directories: _Directories())
      ..onFile = (path) {
        named.add(path);
        return true;
      };
    IOOverrides.runWithIOOverrides(() {
      Directory.current = gone.path;
      gone.deleteSync();
      File('$root/a.txt');
    }, recorder);
    expect(named, ['$root/a.txt']);
  });

  // Windows deletes no working directory.
  test('a test can set its deleted working directory again', () {
    final root = _tempDirectory();
    final gone = Directory('$root/gone')..createSync();
    IOOverrides.runWithIOOverrides(() {
      Directory.current = gone.path;
      gone.deleteSync();
      Directory.current = '.';
      expect(() => Directory.current = '$root/missing', throwsA(isA<FileSystemException>()));
    }, ReadRecorder([root], directories: _Directories()));
  });

  test('reads are incomplete once the directory changed past the recorder', () {
    final root = _tempDirectory();
    final directories = _Directories();
    final recorder = ReadRecorder([root], directories: directories)..setCurrentDirectory(root);
    directories.setCurrentDirectory(_tempDirectory());
    expect(recorder.take().isComplete, isFalse);
    expect(recorder.take().isComplete, isTrue);

    final gone = Directory('$root/gone')..createSync();
    recorder.setCurrentDirectory(gone.path);
    expect(recorder.take().isComplete, isTrue);
    gone.deleteSync();
    expect(recorder.take().isComplete, isTrue);
    expect(recorder.take().isComplete, isTrue);
  });

  group('a relative file or link that is used in a later working directory', () {
    test('counts there too, also in the tests after the one that made it', () {
      final root = _tempDirectory();
      final recorder = ReadRecorder([root], directories: _Directories());
      IOOverrides.runWithIOOverrides(() {
        File('sample.txt');
        Link('link');
        Directory('bin').listSync();
      }, recorder);
      recorder.take();
      for (final name in ['one', 'two']) {
        final directory = Directory('$root/$name')..createSync();
        recorder.setCurrentDirectory(directory.path);
        final (:reads, :isComplete) = recorder.take();
        expect(isComplete, isTrue);
        for (final it in ['sample.txt', 'link', 'bin/hottest.dart']) {
          expect(reads, contains((ReadKind.path, '${directory.path}/$it')));
        }
      }
    });

    test('is announced there', () {
      final root = _tempDirectory();
      final named = <String>[];
      final recorder = ReadRecorder([root], directories: _Directories())
        ..onFile = (path) {
          named.add(path);
          return true;
        };
      IOOverrides.runWithIOOverrides(() => File('sample.txt'), recorder);
      recorder.setCurrentDirectory(root);
      expect(named, ['$root/sample.txt']);
    });

    test('only sends new paths on each return to a directory', () {
      final root = _tempDirectory();
      final other = Directory('$root/other')..createSync();
      final temp = _tempDirectory();
      final named = <String>[];
      final recorder = ReadRecorder([root], directories: _Directories())
        ..onFile = (path) {
          named.add(path);
          return true;
        }
        ..setCurrentDirectory(root)
        ..createFile('first');
      expect(recorder.take().reads, [(ReadKind.path, '$root/first')]);
      recorder
        ..setCurrentDirectory(temp)
        ..setCurrentDirectory(root);
      final back = recorder.take();
      expect(back.isComplete, isTrue);
      expect(back.reads, isEmpty);
      recorder.setCurrentDirectory(other.path);
      expect(named, ['$root/first', '$root/other/first']);
      expect(recorder.take().reads, [(ReadKind.path, '$root/other/first')]);

      recorder
        ..setCurrentDirectory(temp)
        ..createLink('second')
        ..setCurrentDirectory(root)
        ..setCurrentDirectory(other.path);
      expect(named, ['$root/first', '$root/other/first', '$root/second', '$root/other/second']);
      expect(recorder.take().reads, [(ReadKind.path, '$root/second'), (ReadKind.path, '$root/other/second')]);
      recorder
        ..setCurrentDirectory(root)
        ..setCurrentDirectory(temp)
        ..setCurrentDirectory(other.path);
      final (:reads, :isComplete) = recorder.take();
      expect(isComplete, isTrue);
      expect(reads, isEmpty);
    });

    test('can reach the project from a parent or with .. from a sibling', () {
      final parent = _tempDirectory();
      final root = Directory('$parent/project')..createSync();
      final sibling = Directory('$parent/other')..createSync();
      final recorder = ReadRecorder([root.path], directories: _Directories())..createFile('project/file');
      recorder.take();
      recorder.setCurrentDirectory(parent);
      expect(recorder.take().isComplete, isFalse);
      recorder.createFile('../project/file');
      recorder.take();
      recorder.setCurrentDirectory(sibling.path);
      expect(recorder.take().isComplete, isFalse);
    });

    test('is unknown when there are too many, but only once the directory changes', () {
      final root = _tempDirectory();
      final recorder = ReadRecorder([root], directories: _Directories());
      for (int i = 0; i < 2; i++) {
        IOOverrides.runWithIOOverrides(() {
          for (int j = 0; j <= 10000; j++) {
            File('item$i.$j');
          }
        }, recorder);
        expect(recorder.take().isComplete, isTrue);
      }
      recorder.setCurrentDirectory(root);
      expect(recorder.take().isComplete, isFalse);
    });

    test('still counts when the same test file is declared twice', () {
      final root = _tempDirectory();
      final recorder = ReadRecorder([root], directories: _Directories())
        ..startFile('one_test.dart')
        ..createFile('sample.txt');
      recorder.take();
      // A top-level final is not initialized again on the second declaration.
      recorder
        ..startFile('one_test.dart')
        ..setCurrentDirectory(root);
      expect(recorder.take().reads, [(ReadKind.path, '$root/sample.txt')]);
    });

    test('does not count for the next test file', () {
      final root = _tempDirectory();
      final recorder = ReadRecorder([root], directories: _Directories())..startFile('one_test.dart');
      IOOverrides.runWithIOOverrides(() => File('sample.txt'), recorder);
      recorder.startFile('two_test.dart');
      recorder.setCurrentDirectory(root);
      final (:reads, :isComplete) = recorder.take();
      expect(isComplete, isTrue);
      expect(reads, isEmpty);
    });
  });

  test('tells only the hidden files when a test read too much', () {
    final root = _tempDirectory();
    final recorder = ReadRecorder([root]);
    IOOverrides.runWithIOOverrides(() {
      // Outside the project, so they do not count.
      for (int i = 0; i < 25000; i++) {
        File('/elsewhere/$i');
      }
      for (int i = 0; i < 2000; i++) {
        File('$root/item$i');
      }
    }, recorder);
    expect(recorder.take().isComplete, isTrue);
    IOOverrides.runWithIOOverrides(() {
      for (int i = 0; i < 2100; i++) {
        File('$root/item$i');
      }
      File('$root/.tool/config');
    }, recorder);
    final (:reads, :isComplete) = recorder.take();
    expect(isComplete, isFalse);
    expect(reads, [(ReadKind.path, '$root/.tool/config')]);
  });

  test('ignores outside absolute paths on Windows too', () {
    final recorder = ReadRecorder([r'C:\work\app'], isWindows: true);
    for (int i = 0; i < 25000; i++) {
      recorder
        ..note(ReadKind.path, 'C:\\Temp\\item_$i.txt')
        ..note(ReadKind.path, 'd:/elsewhere/.hidden/item_$i');
    }
    expect(recorder.take().isComplete, isTrue);

    // Paths in scope with different case/slashes, dot or parent segments,
    // repeated separators, or non-drive forms are kept (and thus hit the raw
    // limit when there are too many).
    for (final prefix in [
      'c:/work/app/item_',
      r'C:\work\.\app\item_',
      r'C:\work\\app\item_',
      r'C:\Temp\..\work\app\item_',
      'C:item_',
      r'\\?\C:\work\app\item_',
    ]) {
      for (int i = 0; i < 20001; i++) {
        recorder.note(ReadKind.path, '$prefix$i');
      }
      expect(recorder.take().isComplete, isFalse, reason: prefix);
    }

    // Unix dot segments and repeated separators are also kept before normalization.
    final unix = ReadRecorder(['/work/app'], isWindows: false);
    for (final prefix in ['/work/./app/item_', '/work//app/item_']) {
      for (int i = 0; i < 20001; i++) {
        unix.note(ReadKind.path, '$prefix$i');
      }
      expect(unix.take().isComplete, isFalse, reason: prefix);
    }
  });

  test('ignores the case of the project on Windows only', () {
    bool isInScope(String path, {bool isWindows = true}) {
      final root = isWindows ? r'C:\work\App' : '/work/App';
      return isReadInScope(path, [root], isWindows: isWindows);
    }

    expect(isInScope(r'c:\Work\app\data.txt'), isTrue);
    expect(isInScope(r'c:\work\app'), isTrue);
    expect(isInScope(r'c:\work\app2\data.txt'), isFalse);
    for (final output in ['build', '.dart_tool', '.git']) {
      expect(isInScope('c:\\work\\app\\$output\\it'), isFalse, reason: output);
    }
    expect(isInScope(r'c:\work\app\test\failures\it_masterImage.png'), isFalse);
    expect(isInScope('/work/App/data.txt', isWindows: false), isTrue);
    expect(isInScope('/work/app/data.txt', isWindows: false), isFalse);
  });

  test('a file behind a symlink matters before it exists', () {
    final root = _tempDirectory();
    Directory('$root/one').createSync();
    Link('$root/fixtures/link').createSync('../one', recursive: true);
    Link('$root/fixtures/dangling').createSync('../missing.txt');
    Link('$root/fixtures/circle').createSync('circle');
    final reads = FileReads([root]);
    for (final name in ['link/new/later.txt', 'dangling', 'circle']) {
      reads.add({
        'source': name,
        'declaring': false,
        'path': ['$root/fixtures/$name'],
        'list': <String>[],
        'tree': <String>[],
      });
    }
    Iterable<String> readersOf(String path) =>
        reads.readersOf('$root/$path', isStructural: true, isDirectory: false).keys;
    expect(readersOf('missing.txt'), ['dangling']);
    expect(readersOf('one/new/later.txt'), ['link/new/later.txt']);
    // The symlink itself leads to another place.
    expect(readersOf('fixtures/link'), ['link/new/later.txt']);
  });
}

List<(ReadKind, String)> _readsOf(String root, void Function() body) {
  final recorder = ReadRecorder([root]);
  IOOverrides.runWithIOOverrides(body, recorder);
  return recorder.take().reads;
}

/// Other test files in the process share the real working directory.
final class _Directories extends IOOverrides {
  Directory _current = Directory.current;

  @override
  Directory getCurrentDirectory() {
    if (!_current.existsSync()) {
      throw FileSystemException('Deleted working directory', _current.path);
    }
    return _current;
  }

  @override
  void setCurrentDirectory(String path) {
    if (path == '.') {
      return;
    }
    final directory = super.createDirectory(path);
    if (!directory.existsSync()) {
      throw FileSystemException('Missing directory', path);
    }
    _current = directory;
  }
}

ReadRecorder _recorderWithPort(String root) {
  final ReceivePort port = ReceivePort();
  addTearDown(port.close);
  return ReadRecorder([root])
    ..onFile = (String path) {
      // Keep the unsendable ReceivePort captured in onFile, as worker.dart does.
      port.sendPort;
      return true;
    };
}

Future<bool> _existsInIsolate(Directory directory) => Isolate.run(() => directory.existsSync());

Future<
  ({
    bool exists,
    int syncCount,
    int asyncCount,
    String parentPath,
    String absolutePath,
    bool renamedExists,
    bool boxExists,
  })
>
_exerciseDirectoryInIsolate(Directory dir, Directory toCreate, String movedPath, _DirectoryBox box) {
  return Isolate.run(() async {
    final bool exists = dir.existsSync();
    final List<FileSystemEntity> syncEntries = dir.listSync();
    final List<FileSystemEntity> asyncEntries = await dir.list().toList();
    final Directory created = await toCreate.create();
    final Directory renamed = await created.rename(movedPath);
    return (
      exists: exists,
      syncCount: syncEntries.length,
      asyncCount: asyncEntries.length,
      parentPath: dir.parent.path,
      absolutePath: dir.absolute.path,
      renamedExists: renamed.existsSync(),
      boxExists: box.directory.existsSync(),
    );
  });
}

final class _DirectoryBox {
  _DirectoryBox(this.directory);

  final Directory directory;
}

String _tempDirectory() {
  final directory = Directory.systemTemp.createTempSync('hottest_reads_');
  addTearDown(() => directory.deleteSync(recursive: true));
  return directory.resolveSymbolicLinksSync();
}
