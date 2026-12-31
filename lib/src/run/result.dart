import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

/// A test and where its file declares it, when known.
///
/// [timeoutMs] is when the test's own timeout fails it, null without one.
typedef Declaration = ({String file, String name, String? url, int? line, int? column, int? timeoutMs});

extension TestIdentity on Declaration {
  String get testName => name.substring(file.length + 1);
}

/// The same address workers use to run a test.
typedef TestId = ({String file, int position});

List<TestId> testIds(List<Declaration> tests) {
  final counts = <String, int>{};
  return [
    for (final test in tests) (file: test.file, position: counts.update(test.file, (i) => i + 1, ifAbsent: () => 0)),
  ];
}

/// File positions covered by each (file, setup name), excluding the end.
typedef SetupRanges = Map<(String, String), ({int first, int end})>;

/// The tests a worker declared.
///
/// [undeclarable] are the files whose main threw, also alone in a fresh
/// engine or isolate, with the error, see worker.dart.
///
/// [setUps] has the positions of the tests that run each `setUpAll` of a file,
/// without skipped ones. [tearingDown] are the files with a `tearDownAll`.
typedef Declared = ({
  List<Declaration> tests,
  Map<String, String> undeclarable,
  SetupRanges setupRanges,
  Map<String, List<Set<int>>> setUps,
  Set<String> tearingDown,
});

/// Counts the results of all workers, see [TestResult.seq].
int resultSeq = 0;

class TestResult {
  TestResult(
    this.ms,
    this.errors,
    this.output, {
    this.isolationDependent = false,
    bool skipped = false,
    this.blockedBy,
    this.recheckSetup = false,
    this.setUpAllMs = 0,
    this.reported = false,
    this.tearsDown = false,
    this.ranAlone = false,
    this.passedAlone = false,
    this.infraFailure = false,
    this.notRun = false,
    this.flutterSettings = const {},
    this.differingSettings = const [],
    this.cpuMs,
    this.processCpuMs,
    this.worker,
    this.at,
    this.seq,
  }) : skipped = skipped || blockedBy != null;

  /// For `HOTTEST_PROFILE`: when the test ended, in milliseconds since epoch.
  final int? at;

  /// The order results arrived in, over all workers, which tells what ran
  /// before this test in its [worker].
  final int? seq;

  final int ms;

  /// For `HOTTEST_PROFILE`: CPU of the worker process so far, and which one.
  final int? processCpuMs;
  final WorkerId? worker;

  /// CPU time of the thread that ran the test, null where it can't be read.
  final int? cpuMs;

  /// Time spent in setup before this test, excluded from [ms].
  final int setUpAllMs;

  /// The worker reached the test or its hooks, even if setup failed or the test skipped itself.
  final bool reported;

  /// Its file registered a `tearDownAll` or an `addTearDown` inside `setUpAll`.
  final bool tearsDown;
  final List<String> errors;
  final String? output;
  final bool skipped;

  /// The setUpAll that failed before this test could run.
  final String? blockedBy;

  /// Setup failed while diagnosing an earlier test failure.
  final bool recheckSetup;

  /// Failed, then passed on a rerun in a fresh engine or isolate, see
  /// [ranAlone] and [infraFailure] for how it first ran.
  final bool isolationDependent;

  /// Under file/test isolation: this test ran as the first test of its
  /// engine or isolate, so no earlier test in the same engine could have
  /// affected it.
  final bool ranAlone;

  /// Under file isolation: it failed after earlier tests of its file in
  /// order and passed when rerun alone in a fresh engine or isolate.
  final bool passedAlone;

  /// Failed because the worker/engine hung, exited, or failed to start (rather
  /// than a test assertion).
  final bool infraFailure;

  /// Never started: its worker exited in the tearDownAll of an earlier
  /// file, see [TearDownCrash]. Also an [infraFailure], so it never passes.
  final bool notRun;

  /// The Flutter settings that differed at the start of the test from those
  /// its engine started with, each with the value it started with and the
  /// one at the start of the test, see `_changedSettings` in `worker.dart`.
  final Map<String, List<String?>> flutterSettings;

  /// For [passedAlone]: how the Flutter settings at the start of the test
  /// differed between its run alone and its run after the earlier tests of its
  /// file, see [differingSettings].
  final List<String> differingSettings;

  bool get passed => errors.isEmpty && blockedBy == null;

  TestOutcome get outcome {
    if (skipped) {
      return TestOutcome.skipped;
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
