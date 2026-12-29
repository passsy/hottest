/// A failed build that a watch restart can retry after an edit.
abstract class BuildError implements Exception {
  BuildError(this.output, this.summary);

  final String output;
  final String summary;

  @override
  String toString() => output;
}
