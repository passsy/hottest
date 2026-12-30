import 'dart:convert';

import 'package:yaml/yaml.dart';

/// The parts of a dart_test.yaml that change which tests run and how long
/// they may take, as JSON for the workers: `timeout`, `test_on`, `skip` and
/// per tag `skip` and `timeout`. Other keys like `retry`, `concurrency` and
/// `paths` are not supported.
String? testConfigJson(String yaml) {
  final config = loadYaml(yaml);
  if (config is! Map) {
    return null;
  }
  Map<String, Object?> section(Map<dynamic, dynamic> source) {
    return {
      if (source['timeout'] != null) 'timeout': '${source['timeout']}',
      if (source['test_on'] != null) 'test_on': '${source['test_on']}',
      if (source['skip'] != null) 'skip': source['skip'],
    };
  }

  final tags = config['tags'];
  return jsonEncode({
    ...section(config),
    if (tags is Map)
      'tags': {
        for (final MapEntry(:key, :value) in tags.entries)
          '$key': value is Map ? section(value) : const <String, Object?>{},
      },
  });
}

final _annotation = RegExp(r'^@(?:[\w$]+\.)?(Timeout|Skip|Tags)\b', multiLine: true);

/// A string literal without interpolation, triple-quoted ones first. The
/// prefix of a raw string is not part of it.
final _strings = RegExp(
  r"'''(?:\\[\s\S]|(?!''')[^\\$])*'''|"
  r'"""(?:\\[\s\S]|(?!""")[^\\$])*"""|'
  r"(?!''')'(?:\\.|[^'\\$\r\n])*'|"
  r'(?!""")"(?:\\.|[^"\\$\r\n])*"',
);
final _identifiers = RegExp('[A-Za-z_][A-Za-z0-9_]*');
const _literalNames = {
  'Timeout',
  'factor',
  'none',
  'Duration',
  'days',
  'hours',
  'minutes',
  'seconds',
  'milliseconds',
  'microseconds',
  'Skip',
  'Tags',
};

/// Named arguments for `declareFile` from the library annotations
/// `@Timeout`, `@Skip` and `@Tags` of a test file's [source], like
/// `, timeout: Timeout.factor(2)`.
///
/// The entrypoint evaluates them, so only annotations of literals are
/// copied; one that names a constant of the test file would not compile.
/// The import prefix in `@t.Tags(['slow'])` is left out, the entrypoint
/// does not have it.
String fileAnnotationArguments(String source) {
  final header = source.split(RegExp(r'^\s*(library\b|import\b|part\b|void\s+main\b)', multiLine: true)).first;
  final arguments = StringBuffer();
  var copiedUntil = 0;
  for (final match in _annotation.allMatches(header)) {
    if (match.start < copiedUntil) {
      continue;
    }
    final name = match.group(1)!;
    final start = match.end - name.length;
    final expression = _balanced(header, start);
    if (expression == null || !_isLiteral(expression)) {
      continue;
    }
    copiedUntil = start + expression.length;
    switch (name) {
      case 'Timeout':
        arguments.write(', timeout: $expression');
      case 'Skip':
        arguments.write(', skip: $expression.reason ?? true');
      case 'Tags':
        arguments.write(', tags: $expression.tags.toList()');
    }
  }
  return arguments.toString();
}

/// The annotation expression starting at [start], up to its closing
/// parenthesis, or a bare `Timeout.none`.
String? _balanced(String text, int start) {
  final lineEnd = text.indexOf('\n', start);
  final line = text.substring(start, lineEnd == -1 ? text.length : lineEnd);
  final open = line.indexOf('(');
  if (open == -1) {
    return line.trim() == 'Timeout.none' ? 'Timeout.none' : null;
  }
  final masked = text.substring(start).replaceAllMapped(_strings, (match) => ' ' * (match.end - match.start));
  var depth = 0;
  for (var i = open; i < masked.length; i++) {
    if (masked[i] == '(') {
      depth++;
    }
    if (masked[i] == ')') {
      depth--;
      if (depth == 0) {
        return text.substring(start, start + i + 1);
      }
    }
  }
  return null;
}

bool _isLiteral(String expression) {
  final withoutStrings = expression.replaceAll(_strings, ' ');
  if (withoutStrings.contains(RegExp(r'''[$'"]'''))) {
    return false;
  }
  return _identifiers.allMatches(withoutStrings).every((it) => _literalNames.contains(it.group(0)));
}
