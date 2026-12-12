import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

/// A test and where its file declares it, when known.
///
/// [timeoutMs] is when the test's own timeout fails it, null without one.
typedef Declaration = ({String name, String? url, int? line, int? column, int? timeoutMs});

/// The tests a worker declared.
///
/// [undeclarable] are the files whose main threw, also alone in a fresh
/// engine or isolate, with the error, see worker.dart.
typedef Declared = ({List<Declaration> tests, Map<String, String> undeclarable});

/// Counts the results of all workers, see [TestResult.seq].
int resultSeq = 0;

class TestResult {
  TestResult(
    this.ms,
    this.errors,
    this.output, {
    this.isolationDependent = false,
    this.skipped = false,
    this.setUpAllMs = 0,
    this.tearsDown = false,
    this.reliesOnEarlierTests = false,
    this.ranAlone = false,
    this.passedAlone = false,
    this.ranInOrder = false,
    this.infraFailure = false,
    this.notRun = false,
    this.flutterSettings = const {},
    this.differingSettings = const [],
    this.fontsLoaded = false,
    this.cpuMs,
    this.processCpuMs,
    this.worker,
    this.at,
    this.seq,
  });

  /// For `HOTTEST_PROFILE`: when the test ended, in milliseconds since epoch.
  final int? at;

  /// The order results arrived in, over all workers, which tells what ran
  /// before this test in its [worker].
  final int? seq;

  final int ms;

  /// Its file takes down after the last test what it set up.
  final bool tearsDown;

  /// For `HOTTEST_PROFILE`: CPU of the worker process so far, and which one.
  final int? processCpuMs;
  final WorkerId? worker;

  /// CPU time of the thread that ran the test, null where it can't be read.
  final int? cpuMs;

  /// The part of [ms] its file's setUpAll took, when this test ran first.
  final int setUpAllMs;
  final List<String> errors;
  final String? output;
  final bool skipped;

  /// Failed, then passed on a rerun in a fresh engine or isolate, see
  /// [ranAlone], [ranInOrder] and [infraFailure] for how it first ran.
  final bool isolationDependent;

  /// Failed without the tests its file declares before it, passed after
  /// them, which `dart test` and `flutter test` always run first.
  final bool reliesOnEarlierTests;

  /// Under file/test isolation: this test ran as the first test of its
  /// engine or isolate, so no earlier test in the same engine could have
  /// affected it.
  final bool ranAlone;

  /// Under file isolation: it failed after earlier tests of its file in
  /// order and passed when rerun alone in a fresh engine or isolate.
  final bool passedAlone;

  /// Under file isolation: its engine or isolate ran its file's tests from
  /// the first one in order, as flutter test / dart test does.
  final bool ranInOrder;

  /// Failed because the worker/engine hung, exited, or failed to start (rather
  /// than a test assertion). Never classified as relying on earlier tests.
  final bool infraFailure;

  /// Never started: its worker exited in the tearDownAll of an earlier
  /// file, see [TearDownCrash]. Also an [infraFailure], so it never passes.
  final bool notRun;

  /// The Flutter settings that differed at the start of the test from those
  /// its engine started with, each with the value it started with and the
  /// one at the start of the test, see `_changedSettings` in `worker.dart`.
  final Map<String, List<String?>> flutterSettings;

  /// For [reliesOnEarlierTests] and [passedAlone]: how the Flutter settings
  /// at the start of the test differed between its run alone and its run
  /// after the earlier tests of its file, see [differingSettings].
  final List<String> differingSettings;

  /// Whether this test (or its file's `setUpAll`) loaded custom fonts into
  /// `flutter_tester`'s process-global `FontCollection`, which persists across
  /// `Spawn()`ed engines until the worker process is recycled.
  final bool fontsLoaded;

  bool get passed => errors.isEmpty;

  TestOutcome get outcome {
    if (skipped) {
      return TestOutcome.skipped;
    }
    if (reliesOnEarlierTests) {
      return TestOutcome.passed;
    }
    if (isolationDependent) {
      return TestOutcome.flaky;
    }
    return passed ? TestOutcome.passed : TestOutcome.failed;
  }
}

/// One line per Flutter setting that differed at the start of a test between
/// its run [alone] and its run [inOrder], after the earlier tests of its
/// file, from the [TestResult.flutterSettings] of both runs.
List<String> differingSettings({
  required Map<String, List<String?>> alone,
  required Map<String, List<String?>> inOrder,
}) {
  // A run that doesn't list a setting had the value its engine started with,
  // which is the same in every fresh engine.
  String? atStart(Map<String, List<String?>> run, String name) {
    if (run.containsKey(name)) {
      return run[name]!.last;
    }
    return alone[name]?.first ?? inOrder[name]?.first;
  }

  final names = {...alone.keys, ...inOrder.keys}.toList()..sort();
  return [
    for (final name in names)
      if (atStart(alone, name) != atStart(inOrder, name))
        '$name: ${atStart(alone, name) ?? 'not set'} alone, ${atStart(inOrder, name) ?? 'not set'} after the tests before it',
  ];
}
