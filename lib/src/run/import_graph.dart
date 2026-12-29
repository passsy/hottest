import 'package:hottest/src/project/package_config.dart';
import 'package:vm_service/vm_service.dart' as vm;

/// A library: its own file, all its files with the parts, and the files of
/// the libraries it imports and exports.
typedef LibraryFiles = ({String path, Set<String> files, Set<String> dependencies});

/// Which file of the program needs which, to find the test files that a
/// changed file can affect.
///
/// The VM of a worker knows the libraries, see [update]. Files are nodes, as
/// one file is two libraries when it is imported by `package:` and by path.
class ImportGraph {
  ImportGraph({required this.entry, required this.configs});

  /// The generated entry, which imports every test file and config.
  final String entry;

  /// The closest `flutter_test_config.dart` of each test file, which wraps it
  /// without an import.
  final Map<String, String?> configs;

  final Map<String, LibraryFiles> _libraries = {};

  void add(String uri, LibraryFiles library) => _libraries[uri] = library;

  /// Reads the libraries of the program that [service] runs: those it does
  /// not know yet, and those with one of the files [changed].
  Future<void> update(vm.VmService service, {required Set<String> changed, required PackageConfig packages}) async {
    vm.Isolate? isolate;
    for (final ref in (await service.getVM()).isolates ?? const <vm.IsolateRef>[]) {
      final candidate = await service.getIsolate(ref.id!);
      // Not one that a test spawned from another program.
      if (packages.pathOf(Uri.parse(candidate.rootLib?.uri ?? '')) == entry) {
        isolate = candidate;
        break;
      }
    }
    if (isolate == null) {
      throw StateError('No isolate runs $entry.');
    }
    final isolateId = isolate.id!;
    final current = {
      for (final library in isolate.libraries!)
        if (packages.pathOf(Uri.parse(library.uri!)) case final path?) library.uri!: (id: library.id!, path: path),
    };
    _libraries.removeWhere((uri, _) => !current.containsKey(uri));
    final outdated = [
      for (final uri in current.keys)
        if (_libraries[uri]?.files.any(changed.contains) ?? true) uri,
    ].iterator;
    Set<String> paths(Iterable<String?> uris) => {for (final uri in uris) ?packages.pathOf(Uri.parse(uri ?? ''))};
    Future<void> read() async {
      while (outdated.moveNext()) {
        final uri = outdated.current;
        final (:id, :path) = current[uri]!;
        final library = await service.getObject(isolateId, id) as vm.Library;
        add(uri, (
          path: path,
          files: {path, ...paths(library.scripts!.map((it) => it.uri))},
          dependencies: paths(library.dependencies!.map((it) => it.target?.uri)),
        ));
      }
    }

    // One by one takes four times as long.
    await Future.wait([for (var i = 0; i < 32; i++) read()]);
  }

  /// Whether a library has the file [path]. The VM leaves out a part without
  /// declarations.
  bool knows(String path) => _libraries.values.any((it) => it.files.contains(path));

  /// Whether it has the entry and all it runs.
  bool get isComplete {
    final files = {for (final library in _libraries.values) ...library.files};
    return files.contains(entry) && files.containsAll(configs.keys) && files.containsAll(configs.values.nonNulls);
  }

  /// Use the VM to narrow the compiler's list. A source the VM cannot
  /// attribute to a test (such as an empty part) counts against every file.
  Map<String, Set<String>> inputs(Set<String> compiled) {
    final result = {for (final file in configs.keys) file: <String>{}};
    final importers = _importers();
    final tests = configs.keys.toSet();
    for (final path in compiled) {
      final affected = _dependentsOf([path], importers)?.intersection(tests);
      final files = affected == null || affected.isEmpty ? configs.keys : affected;
      for (final file in files) {
        result[file]!.add(path);
      }
    }
    return result;
  }

  Map<String, Set<String>> _importers() {
    final roots = {...configs.keys, ...configs.values.nonNulls};
    final importers = <String, Set<String>>{};
    void addEdge(String from, String to) => (importers[to] ??= {}).add(from);
    for (final library in _libraries.values) {
      for (final file in [...library.files, ...library.dependencies]) {
        // Through the entry, each test file would need all others.
        final isRoot = library.path == entry && roots.contains(file);
        if (!isRoot) {
          addEdge(library.path, file);
        }
      }
    }
    for (final MapEntry(key: test, value: config) in configs.entries) {
      if (config != null) {
        addEdge(test, config);
      }
    }
    return importers;
  }

  /// The files that need one of [paths], and [paths]. Null when that is every
  /// test, like for a library that the worker itself imports.
  Set<String>? dependentsOf(Iterable<String> paths) => _dependentsOf(paths, _importers());

  Set<String>? _dependentsOf(Iterable<String> paths, Map<String, Set<String>> importers) {
    final dependents = {...paths};
    final open = [...dependents];
    while (open.isNotEmpty) {
      for (final importer in importers[open.removeLast()] ?? const <String>{}) {
        if (dependents.add(importer)) {
          open.add(importer);
        }
      }
    }
    return dependents.contains(entry) ? null : dependents;
  }
}

final _startsIsolate = RegExp('spawnHybrid|spawnUri');
final _startsProcess = RegExp(r'\bProcess\s*\.\s*(run|start)');
// Not when a string names the executable. Another file can name one in a
// variable.
final _startsUnknownProcess = RegExp(r'''\bProcess\s*\.\s*(run|start)(Sync)?\b(?!\s*\(\s*r?('[^'$]*'|"[^"$]*"))''');
final _dartExecutable = RegExp(
  r'''resolvedExecutable|Platform\s*\.\s*executable|['"/\\](dart|flutter)(\.exe|\.bat)?['"]''',
);

/// A separate isolate program can load sources outside this import graph.
bool startsIsolate(String source) => _startsIsolate.hasMatch(source);

/// Whether [source] starts another Dart program, whose imports no graph of
/// this one has.
///
/// shortcut: a text search, which misses a script or tool that starts one.
/// Enter reruns those tests.
bool startsDartProgram(String source) =>
    startsIsolate(source) ||
    _startsUnknownProcess.hasMatch(source) ||
    (_startsProcess.hasMatch(source) && _dartExecutable.hasMatch(source));
