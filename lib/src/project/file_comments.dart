/// What a test file says about itself in a comment on a line of its own, like
/// `// hottest: parallel`.
enum FileComment {
  /// Its tests and their setup can run on several workers at once.
  parallel('parallel');

  const FileComment(this._name);

  final String _name;

  String get text => '// hottest: $_name';

  bool isIn(String source) =>
      // Most files have none.
      source.contains(text) && RegExp('^[ \t]*$text(?![\\w-])', multiLine: true).hasMatch(source);
}
