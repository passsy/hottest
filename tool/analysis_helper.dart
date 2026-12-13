// Reads Dart files of a project for hottest, with the analyzer of the
// project, so it knows the project's language.
//
// hottest does not depend on the analyzer. It compiles this file with the
// project's package config, or with one of its own when the project has no
// analyzer, and talks to it over stdin and stdout, one JSON object per line:
//
//   {"id": 1, "op": "changedInitializers", "before": "final a = 1;", "after": "final a = 2;"}
//   {"id": 1, "result": {"changed": ["a"], "parses": true}}
//
// It has to compile with every analyzer from 6.0 on, and with Dart 3.0. So
// it names no AST class that a later analyzer renamed or removed, like
// NamedExpression, NamedArgument or ClassDeclaration.namePart, and uses no
// language feature after Dart 3.0.
//
// The analysis is syntactic: it reads one file and knows no types.

// Dart 3.0 has no private named parameters, and only a dynamic call reads a
// getter that one analyzer has and another doesn't.
// ignore_for_file: prefer_initializing_formals, avoid_dynamic_calls, avoid_catches_without_on_clauses

import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';

void main() {
  stdin.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
    if (line.trim().isEmpty) {
      return;
    }
    final request = jsonDecode(line) as Map<String, Object?>;
    Map<String, Object?> response;
    try {
      response = {'id': request['id'], 'result': handle(request)};
    } catch (error) {
      response = {'id': request['id'], 'error': '$error'};
    }
    stdout.writeln(jsonEncode(response));
  });
}

/// Answers one request of hottest.
Object? handle(Map<String, Object?> request) {
  final op = request['op'];
  switch (op) {
    case 'ping':
      return 'pong';
    case 'changedInitializers':
      final before = request['before'] as String?;
      final after = request['after']! as String;
      return {
        'changed': changedInitializers(before: before, after: after),
        'parses': parses(after) && (before == null || parses(before)),
      };
  }
  throw ArgumentError('Unknown op $op');
}

/// Whether [source] parses without an error.
bool parses(String source) => parseString(content: source, throwIfDiagnostics: false).errors.isEmpty;

/// The initializers of the top-level and static variables in [source] that
/// are not constants, by name (`name` or `Class.name`).
///
/// Hot reload keeps the values of top-level and static variables that were
/// read before the reload. Constants are inlined and do reload. Formatting
/// does not change an initializer, comments are left out.
Map<String, String> retainedInitializers(String source) {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  final collector = _Initializers();
  unit.accept(collector);
  return collector.initializers;
}

/// Names of variables whose initializer differs from [before], which hot
/// reload would not apply.
///
/// Without [before], every initializer may have changed. A new variable
/// gets its initializer on first read and reloads fine.
List<String> changedInitializers({required String? before, required String after}) {
  final now = retainedInitializers(after);
  if (before == null) {
    return now.keys.toList();
  }
  final previous = retainedInitializers(before);
  return [
    for (final entry in now.entries)
      if (previous.containsKey(entry.key) && previous[entry.key] != entry.value) entry.key,
  ];
}

class _Initializers extends RecursiveAstVisitor<void> {
  final Map<String, String> initializers = {};

  @override
  void visitTopLevelVariableDeclaration(TopLevelVariableDeclaration node) => _addAll(node.variables, '');

  @override
  void visitFieldDeclaration(FieldDeclaration node) {
    if (!node.isStatic) {
      return;
    }
    final owner = node.thisOrAncestorOfType<CompilationUnitMember>();
    _addAll(node.fields, owner == null ? '' : '${_nameOf(owner)}.');
  }

  void _addAll(VariableDeclarationList list, String prefix) {
    if (list.isConst) {
      return;
    }
    for (final variable in list.variables) {
      final initializer = variable.initializer;
      if (initializer != null) {
        initializers['$prefix${variable.name.lexeme}'] = initializer.toSource();
      }
    }
  }
}

/// The name of a class, enum, mixin, extension or extension type.
///
/// Where the name is differs between analyzers:
/// - `namePart.typeName` for a class, an enum and an extension type from
///   analyzer 10 on. Analyzers 8 and 9 have `namePart`, but it throws.
/// - `primaryConstructor.typeName` for an extension type in analyzers 11 and
///   12, which have no `name` for one.
/// - `name` before, and for a mixin and an extension. An unnamed extension
///   has none.
String _nameOf(CompilationUnitMember owner) {
  final dynamic member = owner;
  for (final read in <Object? Function()>[
    () => member.namePart.typeName,
    () => member.primaryConstructor.typeName,
    () => member.name,
  ]) {
    try {
      final name = read();
      if (name is Token) {
        return name.lexeme;
      }
    } catch (_) {
      // Not where this analyzer keeps it.
    }
  }
  return owner is ExtensionDeclaration ? 'extension' : '';
}
