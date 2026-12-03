import 'dart:convert';
import 'dart:io';
import 'package:hottest/src/project/paths.dart';

/// The content of test file [file], relative to test/, as a short hash.
String? hashOfTestFile(String file) {
  final source = File('test/$file');
  return source.existsSync() ? source.readAsStringSync().hashCode.toRadixString(16) : null;
}

/// Timings and failures of earlier runs, which order the queue.
class History {
  History() {
    if (_timingsFile.existsSync()) {
      timings = (jsonDecode(_timingsFile.readAsStringSync()) as Map).cast<String, int>();
    }
    if (_failedFile.existsSync()) {
      failed = (jsonDecode(_failedFile.readAsStringSync()) as List).cast<String>().toSet();
    }
    if (_tearingDownFile.existsSync()) {
      tearingDown = (jsonDecode(_tearingDownFile.readAsStringSync()) as List).cast<String>().toSet();
    }
    if (_setUpFile.existsSync()) {
      setUpMs = (jsonDecode(_setUpFile.readAsStringSync()) as Map).cast<String, int>();
    }
    ownWorkerHashes = _unchanged(_ownWorkerFile);
    otherBindingHashes = _unchanged(_otherBindingFile);
    declaresBindingHashes = _unchanged(_declaresBindingFile);
    if (_orderedFile.existsSync()) {
      final all = (jsonDecode(_orderedFile.readAsStringSync()) as Map).cast<String, Map<String, dynamic>>();
      // A changed file may no longer rely on its order, it runs in parallel
      // again and shows whether it does.
      ordered = {
        for (final MapEntry(key: file, value: entry) in all.entries)
          if (entry['hash'] == hashOfTestFile(file)) file: OrderedFile.fromJson(entry),
      };
    }
  }

  /// The test files in [json], a map of file to the hash of its content,
  /// that did not change since.
  static Map<String, String?> _unchanged(File json) {
    if (!json.existsSync()) {
      return {};
    }
    final all = (jsonDecode(json.readAsStringSync()) as Map).cast<String, String?>();
    return {
      for (final MapEntry(key: file, value: hash) in all.entries)
        if (hash == hashOfTestFile(file)) file: hash,
    };
  }

  Map<String, int> timings = {};
  static File get _timingsFile => File('$outDir/timings.json');

  /// Tests that failed when they last ran, in this or an earlier run.
  Set<String> failed = {};
  static File get _failedFile => File('$outDir/failed.json');

  /// What sharing a file with another worker cost, by file.
  Map<String, int> setUpMs = {};
  static File get _setUpFile => File('$outDir/set_up.json');

  /// Files that took down after their last test what they set up, which a
  /// worker only knows once it ran their setUpAll. Kept in one worker from
  /// the start of the next run.
  Set<String> tearingDown = {};
  static File get _tearingDownFile => File('$outDir/tearing_down.json');

  /// Files whose tests rely on the tests before them, so they run in one
  /// worker in order.
  Map<String, OrderedFile> ordered = {};
  static File get _orderedFile => File('$outDir/ordered.json');

  /// Files that only pass in a fresh worker of their own, like `flutter
  /// test` runs every file: they install a test binding while they run, or
  /// rely on what a fresh isolate has, like no binding at all. By file, with
  /// the hash of its content, so a changed file shares workers again.
  Map<String, String?> ownWorkerHashes = {};
  Set<String> get ownWorker => ownWorkerHashes.keys.toSet();

  void markOwnWorker(String file) => ownWorkerHashes[file] = hashOfTestFile(file);
  static File get _ownWorkerFile => File('$outDir/own_worker.json');

  /// Files that wanted another test binding than the default one, by file,
  /// with the hash of its content.
  Map<String, String?> otherBindingHashes = {};
  Set<String> get otherBinding => otherBindingHashes.keys.toSet();

  void markOtherBinding(Iterable<String> files) {
    otherBindingHashes = {for (final file in files) file: hashOfTestFile(file)};
  }

  static File get _otherBindingFile => File('$outDir/other_binding.json');

  /// Files without a `testWidgets` that install a test binding while they
  /// declare their tests, like with `TestWidgetsFlutterBinding
  /// .ensureInitialized()` in their main, by file, with the hash of its
  /// content. Their tests always see a binding, so they run in the workers
  /// with the default one, not in those without, see
  /// `WorkerPool.bindingFree`.
  Map<String, String?> declaresBindingHashes = {};
  Set<String> get declaresBinding => declaresBindingHashes.keys.toSet();

  void markDeclaresBinding(String file) => declaresBindingHashes[file] = hashOfTestFile(file);
  static File get _declaresBindingFile => File('$outDir/declares_binding.json');

  void markOrdered(String file, {required String test, required String? reliesOn}) {
    ordered[file] = OrderedFile(hash: hashOfTestFile(file), test: test, reliesOn: reliesOn);
  }

  void save() {
    _timingsFile.writeAsStringSync(jsonEncode(timings));
    _failedFile.writeAsStringSync(jsonEncode(failed.toList()..sort()));
    _orderedFile.writeAsStringSync(
      jsonEncode({for (final MapEntry(key: file, value: entry) in ordered.entries) file: entry.toJson()}),
    );
    _setUpFile.writeAsStringSync(jsonEncode(setUpMs));
    _tearingDownFile.writeAsStringSync(jsonEncode(tearingDown.toList()..sort()));
    _ownWorkerFile.writeAsStringSync(jsonEncode(ownWorkerHashes));
    _otherBindingFile.writeAsStringSync(jsonEncode(otherBindingHashes));
    _declaresBindingFile.writeAsStringSync(jsonEncode(declaresBindingHashes));
  }
}

/// Why a test file runs in one worker in order, see [History.ordered].
class OrderedFile {
  const OrderedFile({required this.hash, required this.test, required this.reliesOn});

  factory OrderedFile.fromJson(Map<String, dynamic> json) {
    return OrderedFile(
      hash: json['hash'] as String?,
      test: json['test'] as String,
      reliesOn: json['reliesOn'] as String?,
    );
  }

  /// The content of the file when it showed it, see [hashOfTestFile].
  final String? hash;

  /// The test that failed without the tests before it.
  final String test;

  /// The test it relies on, null when not known.
  final String? reliesOn;

  Map<String, Object?> toJson() => {'hash': hash, 'test': test, 'reliesOn': reliesOn};
}
