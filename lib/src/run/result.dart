import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

/// A test and where its file declares it, when known.
///
/// [timeoutMs] is when the test's own timeout fails it, null without one.
typedef Declaration = ({String name, String? url, int? line, int? column, int? timeoutMs});

/// The tests a worker declared, and the files it left out for their binding.
///
/// [binding] is the type of the test binding the worker has after declaring,
/// null without one or outside Flutter.
/// [undeclarable] are the files of [otherBinding] whose main threw, with the
/// error, see worker.dart.
/// [widgetFree] are the declared files without a `testWidgets`, which may
/// run without a binding, empty outside Flutter.
typedef Declared = ({
  List<Declaration> tests,
  List<String> otherBinding,
  Map<String, String> undeclarable,
  String? binding,
  List<String> widgetFree,
});

/// Counts the results of all workers, see [TestResult.seq].
int resultSeq = 0;

class TestResult {
  TestResult(
    this.ms,
    this.errors,
    this.output, {
    this.isolationDependent = false,
    this.after,
    this.ranAfter = 0,
    this.skipped = false,
    this.setUpAllMs = 0,
    this.tearsDown = false,
    this.reliesOnEarlierTests = false,
    this.ranAlone = false,
    this.passedAlone = false,
    this.ranInOrder = false,
    this.infraFailure = false,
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

  /// Failed in a shared worker, passed alone in a fresh one.
  final bool isolationDependent;

  /// The test that ran right before it in the shared worker it failed in,
  /// null when it ran first there, and how many tests ran there before it.
  final int? after;
  final int ranAfter;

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

  bool get passed => errors.isEmpty;

  /// A failure the run has not yet told from a flaky test, which a fresh
  /// worker replays (used under shared isolation).
  bool get needsReplay => !passed && !isolationDependent;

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
