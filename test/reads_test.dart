@TestOn('!windows')
library;

import 'dart:io';

import 'package:hottest/src/reads.dart';
import 'package:hottest/src/run/file_reads.dart';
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

  test('a test can name files after it deleted its working directory', () {
    final before = Directory.current;
    addTearDown(() => Directory.current = before);
    final root = _tempDirectory();
    final gone = Directory('$root/gone')..createSync();
    final named = <String>[];
    final recorder = ReadRecorder([root])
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

  test('only operations clearly outside the roots allow reuse', () {
    final recorder = ReadRecorder(['/work/app']);
    recorder.note(ReadKind.list, '/work/app-temp');
    expect(recorder.canReuse, isTrue);
    recorder.note(ReadKind.list, '/work/app-temp/../app');
    expect(recorder.canReuse, isFalse);
    for (final path in ['', 'relative', '/work/app', '/work/app/data']) {
      final inside = ReadRecorder(['/work/app'])..note(ReadKind.list, path);
      expect(inside.canReuse, isFalse, reason: path);
    }
  });

  group('paths that look like they are outside the project', () {
    (String root, String temp) directories() {
      final root = _tempDirectory();
      final temp = _tempDirectory();
      File('$root/d.txt').writeAsStringSync('ok');
      File('$temp/own.txt').writeAsStringSync('ok');
      return (root, temp);
    }

    bool canReuseWith(String root, void Function() body) {
      final recorder = ReadRecorder([root]);
      IOOverrides.runWithIOOverrides(body, recorder);
      return recorder.canReuse;
    }

    test('a missing home and files below it stay outside the project', () {
      final recorder = ReadRecorder([_tempDirectory()]);
      final home = '/home/hottest-missing-$pid';
      IOOverrides.runWithIOOverrides(() {
        File('$home/a.txt');
        File('$home/nested/b.txt');
        File(home);
      }, recorder);
      expect(recorder.take().reads, isEmpty);
      expect(recorder.canReuse, isTrue);
    }, testOn: 'mac-os');

    test('naming a missing file does not call the directory override', () {
      final (root, temp) = directories();
      final recorder = ReadRecorder([root]);
      final previous = IOOverrides.current;
      IOOverrides.global = recorder;
      try {
        IOOverrides.runZoned(
          () => File('$temp/missing.txt'),
          createDirectory: (_) => throw StateError('unexpected directory'),
        );
      } finally {
        IOOverrides.global = previous;
      }
      expect(recorder.canReuse, isTrue);
    });

    test('rule out reuse when a symlink leads into the project', () {
      final (root, temp) = directories();
      Link('$temp/project').createSync(root);
      Link('$temp/file').createSync('$root/d.txt');
      Link('$temp/later').createSync('$root/missing.txt');
      for (final path in ['project/d.txt', 'project/missing/new.txt', 'file', 'later', '/project/d.txt']) {
        expect(canReuseWith(root, () => File('$temp/$path')), isFalse, reason: path);
      }
      for (final path in ['later/', 'later//']) {
        expect(canReuseWith(root, () => Directory('$temp/$path').existsSync()), isFalse, reason: path);
      }
      expect(canReuseWith(root, () => Directory('$temp/project').existsSync()), isFalse);
      expect(canReuseWith(root, () => Directory('$temp/project/new').createSync()), isFalse);
    });

    test('rule out reuse when a listing finds the project', () async {
      final (root, temp) = directories();
      expect(canReuseWith(root, () => Directory(temp).listSync()), isTrue);
      Link('$temp/file').createSync('$root/d.txt');
      expect(canReuseWith(root, () => Directory(temp).listSync()), isFalse);
      final recorder = ReadRecorder([root]);
      await IOOverrides.runWithIOOverrides(() => Directory(temp).list().drain<void>(), recorder);
      expect(recorder.canReuse, isFalse);
    });

    test('rule out reuse in another case', () {
      final (root, _) = directories();
      final path = '${root.toUpperCase()}/d.txt';
      // Only then it is the same file.
      expect(canReuseWith(root, () => File(path)), !File(path).existsSync());
    });

    test('rule out reuse with repeated separators', () {
      final (root, temp) = directories();
      final name = root.split('/').last;
      expect(canReuseWith(root, () => File('${Directory(root).parent.path}//$name/d.txt')), isFalse);
      expect(canReuseWith(root, () => File('$temp//own.txt')), isTrue);
    });

    test('allow reuse in a temporary directory', () {
      final (root, temp) = directories();
      final reusable = canReuseWith(root, () {
        Link('$temp/link').createSync('own.txt');
        for (final name in ['own.txt', 'link', 'new/later.txt']) {
          File('$temp/$name').existsSync();
        }
        Directory('$temp/new').createSync();
        Directory(temp).listSync(recursive: true);
      });
      expect(reusable, isTrue);
    });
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

String _tempDirectory() {
  final directory = Directory.systemTemp.createTempSync('hottest_reads_');
  addTearDown(() => directory.deleteSync(recursive: true));
  return directory.resolveSymbolicLinksSync();
}
