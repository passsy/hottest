// Reads the test files of a project for hottest, with the analyzer of the
// project, so it knows the project's language.
//
// hottest does not depend on the analyzer. It compiles this file with the
// project's package config, or with one of its own when the project has no
// analyzer, and talks to it over stdin and stdout, one JSON object per line:
//
//   {"id": 1, "op": "sharedSetUps", "paths": ["/abs/test/a_test.dart"]}
//   {"id": 1, "result": {"/abs/test/a_test.dart": {"line": 3, "name": "events"}}}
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
import 'package:analyzer/source/line_info.dart';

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
    case 'sharedSetUps':
      return _byPath(request, sharedSetUp);
    // Only tool/check_analyzer_versions.dart asks, sharedSetUps hides most
    // of what the scanner finds.
    case 'sharedTestVariables':
      return _byPath(request, sharedTestVariables);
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

/// [analyze] for every path of the request, or the error it threw.
Map<String, Object?> _byPath(
  Map<String, Object?> request,
  Object? Function(String source, {required String path}) analyze,
) {
  final paths = (request['paths']! as List).cast<String>();
  final results = <String, Object?>{};
  for (final path in paths) {
    try {
      results[path] = analyze(File(path).readAsStringSync(), path: path);
    } catch (error) {
      results[path] = {'error': error is FormatException ? error.message : '$error'};
    }
  }
  return results;
}

/// Whether [source] parses without an error.
bool parses(String source) => parseString(content: source, throwIfDiagnostics: false).errors.isEmpty;

/// The variables the tests of one file share through closures.
///
/// A variable declared in `main()` or a `group()` body lives as long as the
/// file's tests. When `setUpAll` or a test assigns or changes it and nothing
/// resets it in `setUp`, `tearDown` or `addTearDown`, a later test sees what
/// an earlier one left.
///
/// Each as `{name, declarationLine, reason, line}`, with the reason
/// `assignedInSetUpAll`, `assignedInTest` or `mutatedWithoutReset`, and the
/// line where it is assigned or changed. Throws a [FormatException] when
/// [source] does not parse.
List<Map<String, Object?>> sharedTestVariables(String source, {required String path}) {
  final result = parseString(content: source, path: path, throwIfDiagnostics: false);
  if (result.errors.isNotEmpty) {
    throw FormatException('$path does not parse: ${result.errors.first.message}');
  }
  final main = _mainOf(result.unit);
  if (main == null) {
    return const [];
  }
  final scanner = _Scanner(result.lineInfo);
  scanner.scanBody(main.functionExpression.body, const {});
  final findings = scanner.findings()
    ..sort((a, b) => (a['declarationLine']! as int).compareTo(b['declarationLine']! as int));
  return findings;
}

/// The object `main()` of a test file creates and its tests change, as
/// `{line, name}`, null without one.
///
/// A test may rely on what the tests before it did to that object, so the
/// tests of the file belong in one worker, in order. A variable a test
/// assigns itself is no reason, like a server each test starts and
/// `tearDown` closes. Throws a [FormatException] when [source] does not
/// parse.
Map<String, Object?>? sharedSetUp(String source, {required String path}) {
  final changed = sharedTestVariables(source, path: path).where((it) => it['reason'] == 'mutatedWithoutReset').toList();
  if (changed.isEmpty) {
    return null;
  }
  // The first one the file declares.
  final variable = changed.first;
  return {'line': variable['declarationLine'], 'name': variable['name']};
}

FunctionDeclaration? _mainOf(CompilationUnit unit) {
  for (final declaration in unit.declarations) {
    if (declaration is FunctionDeclaration && declaration.name.lexeme == 'main') {
      return declaration;
    }
  }
  return null;
}

/// The expression an argument passes: itself, or the value of a named one.
///
/// Up to analyzer 12 a named argument is a NamedExpression, an expression
/// that starts with a label. From 13 on it is a NamedArgument, which is no
/// expression.
AstNode _valueOf(AstNode argument) {
  if (argument is Expression && argument.childEntities.first is! Label) {
    return argument;
  }
  return argument.childEntities.whereType<Expression>().last;
}

/// Whether [node] is a named argument, see [_valueOf].
bool _isNamedArgument(AstNode node) {
  return node.parent is ArgumentList && (node is! Expression || node.childEntities.first is Label);
}

/// What a callback of a test file is for, by the function it is passed to.
enum _Role {
  /// `setUp`, `tearDown` and `addTearDown` run around every test, so what
  /// they assign is fresh for each test.
  reset,
  setUpAll,

  /// `tearDownAll` runs after the last test, nothing sees what it does.
  ignored,
  test,
}

_Role _roleOf(String function) {
  switch (function) {
    case 'setUp':
    case 'tearDown':
    case 'addTearDown':
      return _Role.reset;
    case 'setUpAll':
      return _Role.setUpAll;
    case 'tearDownAll':
      return _Role.ignored;
  }
  // test, testWidgets and any other wrapper.
  return _Role.test;
}

const Set<String> _mutatingMethods = {
  'add',
  'addAll',
  'addEntries',
  'clear',
  'insert',
  'insertAll',
  'putIfAbsent',
  'remove',
  'removeAt',
  'removeLast',
  'removeRange',
  'removeWhere',
  'retainWhere',
  'setAll',
  'setRange',
  'shuffle',
  'sort',
  'update',
  'updateAll',
};

class _Variable {
  _Variable(this.name, this.line);

  final String name;
  final int line;
  int? assignedInSetUpAll;
  int? assignedInTest;
  int? mutated;
  bool reset = false;
}

class _Scanner {
  _Scanner(this._lineInfo);

  final LineInfo _lineInfo;
  final List<_Variable> _variables = [];

  int _line(AstNode node) => _lineInfo.getLocation(node.offset).lineNumber;

  /// Scans the body of `main()` or of a `group()` callback.
  void scanBody(FunctionBody body, Map<String, _Variable> outer) {
    final visible = {...outer};
    if (body is BlockFunctionBody) {
      _scanStatements(body.block.statements, visible);
    } else if (body is ExpressionFunctionBody) {
      _scanExpression(body.expression, visible);
    }
  }

  void _scanStatements(Iterable<Statement> statements, Map<String, _Variable> visible) {
    for (final statement in statements) {
      _scanStatement(statement, visible);
    }
  }

  void _scanStatement(Statement statement, Map<String, _Variable> visible) {
    if (statement is VariableDeclarationStatement) {
      for (final variable in statement.variables.variables) {
        final declared = _Variable(variable.name.lexeme, _line(variable));
        _variables.add(declared);
        visible[declared.name] = declared;
      }
    } else if (statement is ExpressionStatement) {
      _scanExpression(statement.expression, visible);
      // shortcut: tests declared in loops and ifs see the variables of the
      // enclosing body, not the loop variable; enough to find the leaks.
    } else if (statement is Block) {
      _scanStatements(statement.statements, {...visible});
    } else if (statement is ForStatement) {
      _scanStatement(statement.body, {...visible});
    } else if (statement is WhileStatement) {
      _scanStatement(statement.body, {...visible});
    } else if (statement is DoStatement) {
      _scanStatement(statement.body, {...visible});
    } else if (statement is IfStatement) {
      _scanStatement(statement.thenStatement, {...visible});
      final elseStatement = statement.elseStatement;
      if (elseStatement != null) {
        _scanStatement(elseStatement, {...visible});
      }
    }
  }

  void _scanExpression(Expression expression, Map<String, _Variable> visible) {
    if (expression is! MethodInvocation) {
      return;
    }
    final function = expression.methodName.name;
    final List<AstNode> arguments = [for (final AstNode it in expression.argumentList.arguments) _valueOf(it)];
    if (function == 'group') {
      for (final callback in arguments.whereType<FunctionExpression>()) {
        scanBody(callback.body, visible);
      }
      return;
    }
    // All arguments, so a tear-off like tearDown(events.clear) counts too.
    final isTearDown = function == 'tearDown' || function == 'addTearDown';
    final usages = _Usages(this, visible, _roleOf(function), isTearDown: isTearDown);
    for (final argument in arguments) {
      argument.accept(usages);
    }
  }

  List<Map<String, Object?>> findings() {
    Map<String, Object?> finding(_Variable variable, String reason, int line) {
      return {'name': variable.name, 'declarationLine': variable.line, 'reason': reason, 'line': line};
    }

    Map<String, Object?>? findingOf(_Variable variable) {
      if (variable.reset) {
        return null;
      }
      final assignedInSetUpAll = variable.assignedInSetUpAll;
      if (assignedInSetUpAll != null) {
        return finding(variable, 'assignedInSetUpAll', assignedInSetUpAll);
      }
      final assignedInTest = variable.assignedInTest;
      if (assignedInTest != null) {
        return finding(variable, 'assignedInTest', assignedInTest);
      }
      final mutated = variable.mutated;
      if (mutated != null) {
        return finding(variable, 'mutatedWithoutReset', mutated);
      }
      return null;
    }

    return [
      for (final variable in _variables)
        if (findingOf(variable) case final finding?) finding,
    ];
  }
}

/// Records how one callback uses the variables declared around it.
class _Usages extends RecursiveAstVisitor<void> {
  _Usages(this._scanner, Map<String, _Variable> visible, this._role, {required bool isTearDown})
    : _visible = visible,
      _isTearDown = isTearDown;

  final _Scanner _scanner;
  final _Role _role;

  /// A tear down that changes a shared object undoes what the test did.
  final bool _isTearDown;
  Map<String, _Variable> _visible;

  _Variable? _variable(Expression? expression) {
    return expression is SimpleIdentifier ? _visible[expression.name] : null;
  }

  void _assigned(_Variable variable, AstNode at) {
    final line = _scanner._line(at);
    switch (_role) {
      case _Role.reset:
        variable.reset = true;
      case _Role.setUpAll:
        variable.assignedInSetUpAll ??= line;
      case _Role.test:
        variable.assignedInTest ??= line;
      case _Role.ignored:
        break;
    }
  }

  void _mutated(_Variable variable, AstNode at, {required String method}) {
    switch (_role) {
      case _Role.reset when method == 'clear':
        variable.reset = true;
      case _Role.reset when _isTearDown:
        break;
      case _Role.reset || _Role.setUpAll || _Role.test:
        variable.mutated ??= _scanner._line(at);
      case _Role.ignored:
        break;
    }
  }

  @override
  void visitFunctionExpression(FunctionExpression node) {
    // A parameter or local with the same name hides the shared variable.
    final shadowed = _DeclaredNames.of(node);
    final outer = _visible;
    _visible = {
      for (final entry in outer.entries)
        if (!shadowed.contains(entry.key)) entry.key: entry.value,
    };
    super.visitFunctionExpression(node);
    _visible = outer;
  }

  @override
  void visitAssignmentExpression(AssignmentExpression node) {
    final left = node.leftHandSide;
    final assigned = _variable(left);
    final changed = _variable(_targetOf(left));
    if (assigned != null) {
      _assigned(assigned, node);
    } else if (changed != null) {
      _mutated(changed, node, method: '[]=');
    }
    super.visitAssignmentExpression(node);
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    // A tear-off like addTearDown(events.clear) clears without a call.
    final variable = _variable(node.prefix);
    final isClearTearOff = _role == _Role.reset && node.identifier.name == 'clear';
    if (variable != null && isClearTearOff) {
      variable.reset = true;
    }
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitPostfixExpression(PostfixExpression node) {
    final variable = _variable(node.operand);
    if (variable != null) {
      _assigned(variable, node);
    }
    super.visitPostfixExpression(node);
  }

  @override
  void visitPrefixExpression(PrefixExpression node) {
    final isIncrement = node.operator.type == TokenType.PLUS_PLUS || node.operator.type == TokenType.MINUS_MINUS;
    final variable = _variable(node.operand);
    if (variable != null && isIncrement) {
      _assigned(variable, node);
    }
    super.visitPrefixExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final method = node.methodName.name;
    final variable = _variable(node.realTarget);
    if (variable != null && _mutatingMethods.contains(method) && !_isValueUsed(node)) {
      _mutated(variable, node, method: method);
    }
    // Registered inside a test, but runs after it like tearDown.
    final isTearDown = method == 'addTearDown' && node.target == null;
    if (isTearDown) {
      node.argumentList.accept(_Usages(_scanner, _visible, _Role.reset, isTearDown: true));
      return;
    }
    super.visitMethodInvocation(node);
  }
}

/// Whether the result of [call] goes somewhere, like `time.add(duration)` of
/// an immutable value, which returns a new one. A call that changes its
/// target stands alone.
bool _isValueUsed(MethodInvocation call) {
  final parent = call.parent;
  return parent is ArgumentList ||
      (parent != null && _isNamedArgument(parent)) ||
      parent is VariableDeclaration ||
      (parent is AssignmentExpression && parent.rightHandSide == call);
}

/// The object an assignment like `list[0] = x` or `user.name = x` changes.
Expression? _targetOf(Expression expression) {
  if (expression is IndexExpression) {
    return expression.realTarget;
  }
  if (expression is PropertyAccess) {
    return expression.realTarget;
  }
  if (expression is PrefixedIdentifier) {
    return expression.prefix;
  }
  return null;
}

/// Names a function declares itself: parameters and locals.
class _DeclaredNames extends RecursiveAstVisitor<void> {
  final Set<String> names = {};

  static Set<String> of(FunctionExpression function) {
    final visitor = _DeclaredNames();
    for (final parameter in function.parameters?.parameters ?? <FormalParameter>[]) {
      final name = parameter.name;
      if (name != null) {
        visitor.names.add(name.lexeme);
      }
    }
    function.body.accept(visitor);
    return visitor.names;
  }

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    names.add(node.name.lexeme);
    super.visitVariableDeclaration(node);
  }

  @override
  void visitDeclaredIdentifier(DeclaredIdentifier node) {
    names.add(node.name.lexeme);
    super.visitDeclaredIdentifier(node);
  }

  @override
  void visitFunctionExpression(FunctionExpression node) {
    // Locals of nested closures only hide the variable inside them, which
    // visitFunctionExpression of _Usages handles when it gets there.
  }
}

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
