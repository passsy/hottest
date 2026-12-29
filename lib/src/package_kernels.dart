/// Which compiled package kernels a program can start from.
///
/// The frontend server splits a program into one kernel per package. Each
/// is valid for other programs as long as the package, everything it depends
/// on and the compile options are the same, which is what its key captures.
/// A worktree, a fresh clone or another project on the same SDK then starts
/// its compile from them and compiles only its own code.
library;

/// A package of the program, as pub resolved it.
class PackageNode {
  PackageNode({required this.version, required this.dependencies, this.files = ''});

  final String version;

  final List<String> dependencies;

  /// Identifies the files of a package that a version does not pin, like a
  /// path dependency or the Flutter SDK, empty for a hosted package.
  final String files;
}

/// The key of every package's kernel in [packages], from the [config] of the
/// compile and the keys of the packages it depends on.
///
/// A kernel refers to the declarations of the packages it was compiled
/// against, so a package keeps its key only while its dependencies keep
/// theirs.
Map<String, String> packageKernelKeys(String config, Map<String, PackageNode> packages) {
  final keys = <String, String>{};
  final visiting = <String>{};

  String keyOf(String name) {
    final known = keys[name];
    if (known != null) {
      return known;
    }
    final package = packages[name];
    if (package == null || !visiting.add(name)) {
      // Not resolved, or a dependency cycle: the name is all there is.
      return name;
    }
    final dependencies = [
      for (final dependency in [...package.dependencies]..sort()) keyOf(dependency),
    ];
    visiting.remove(name);
    return keys[name] = stableHash([config, name, package.version, package.files, ...dependencies]);
  }

  for (final name in packages.keys) {
    keyOf(name);
  }
  return keys;
}

/// The names of [packages], each after the packages it depends on.
///
/// The frontend server binds the references of an imported kernel while it
/// reads it, so a kernel has to come after those of its dependencies.
List<String> dependencyOrder(Map<String, PackageNode> packages) {
  final ordered = <String>[];
  final seen = <String>{};

  void visit(String name) {
    if (!seen.add(name)) {
      return;
    }
    for (final dependency in [...?packages[name]?.dependencies]..sort()) {
      visit(dependency);
    }
    if (packages.containsKey(name)) {
      ordered.add(name);
    }
  }

  for (final name in packages.keys.toList()..sort()) {
    visit(name);
  }
  return ordered;
}

/// Reads `.dart_tool/package_graph.json` into the packages, with no files.
Map<String, PackageNode> packageGraph(Map json) {
  return {
    for (final package in (json['packages'] as List).cast<Map>())
      package['name'] as String: PackageNode(
        version: package['version'] as String? ?? '',
        dependencies: [
          ...(package['dependencies'] as List? ?? const []).cast<String>(),
          // The root package's dev dependencies, which its tests import.
          ...(package['devDependencies'] as List? ?? const []).cast<String>(),
        ],
      ),
  };
}

/// Whether [root] needs [package], through its dependencies, its own dev
/// dependencies, or theirs, in `.dart_tool/package_graph.json`.
///
/// In a pub workspace the package config lists the packages of every member,
/// the graph tells which of them this one reaches.
bool reaches(Map graphJson, String root, String package) =>
    dependenciesOf(packagesByName(graphJson), root).contains(package);

Map<String, Map> packagesByName(Map graphJson) => {
  for (final it in (graphJson['packages'] as List).cast<Map>()) it['name'] as String: it,
};

/// Only [root] needs its dev dependencies, even in a workspace.
Iterable<String> dependenciesOf(Map<String, Map> packages, String root) sync* {
  final seen = <String>{};
  final pending = [
    ...(packages[root]?['dependencies'] as List? ?? const []).cast<String>(),
    ...(packages[root]?['devDependencies'] as List? ?? const []).cast<String>(),
  ];
  while (pending.isNotEmpty) {
    final name = pending.removeLast();
    if (seen.add(name)) {
      yield name;
      pending.addAll((packages[name]?['dependencies'] as List? ?? const []).cast<String>());
    }
  }
}

/// FNV-1a, the same in every run, unlike [String.hashCode].
String stableHash(List<String> parts) {
  var hash = 0xcbf29ce484222325;
  for (final unit in parts.join('\u0000').codeUnits) {
    hash ^= unit;
    hash *= 0x100000001b3;
  }
  return (hash >>> 32).toRadixString(16) + (hash & 0xFFFFFFFF).toRadixString(16).padLeft(8, '0');
}
