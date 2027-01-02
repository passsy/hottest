/// One group's hook, accumulated across workers under per-test isolation.
class HookResult {
  HookResult(this.file, this.name, {required this.setup});

  final String file;
  final String name;
  final bool setup;
  final errors = <String>{};
  final output = StringBuffer();
  Duration duration = Duration.zero;

  /// A fresh engine recovered after a failed setup in file isolation.
  bool recovered = false;

  /// Tests stay blocked by it. In a parallel file, it can recover in one part
  /// and keep failing in another.
  bool blocksTests = false;

  bool get flaky => recovered && !blocksTests;

  /// A failed or recovered hook prevents reuse on the next run.
  bool get preventsReuse => failed || flaky;

  bool get failed => errors.isNotEmpty && !flaky;
}

/// A hook may run on several workers. A later pass must not erase a failure.
class HookResults {
  final _hooks = <(String, String), HookResult>{};

  HookResult get(String file, String name, {required bool setup}) =>
      _hooks.putIfAbsent((file, name), () => HookResult(file, name, setup: setup));

  /// Return the completed run and reset the pool for the next watch cycle.
  List<HookResult> take() {
    final hooks = _hooks.values.toList();
    _hooks.clear();
    return hooks;
  }
}

typedef HookLocations = Map<(String, String), ({String? url, int? line, int? column})>;
