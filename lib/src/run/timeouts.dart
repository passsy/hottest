import 'dart:math';
import 'package:hottest/src/progress.dart';

/// How long after its own timeout a test that still did not end gets its
/// worker killed: it blocks the isolate, so its timeout can't fire.
const hardTimeoutGrace = Duration(seconds: 30);

/// How long the running tests of a cancelled run get to end on their own,
/// before their workers are killed. Whoever cancelled it waits for the next.
const cancelGrace = Duration(seconds: 2);

String hungMessage(Duration limit) {
  return 'hung: still running after ${formatDuration(limit)}, so it blocks its worker, which was killed';
}

/// Hard limit for a worker that cannot fire its own timeout.
Duration? hardLimit(int? timeoutMs, {Duration? maxLimit}) {
  Duration? limit;
  if (timeoutMs != null) {
    limit = Duration(milliseconds: timeoutMs) + hardTimeoutGrace;
  }
  if (maxLimit != null && (limit == null || maxLimit < limit)) {
    limit = maxLimit;
  }
  return limit;
}

/// How long a test with [knownMs] from an earlier run may take in a shared
/// worker: 30 seconds like the default timeout of `dart test`, or four times
/// as long as it took before.
Duration sharedLimit(int? knownMs) {
  return Duration(milliseconds: max(30000, 4 * (knownMs ?? 0)));
}

/// How long a failed test with [knownMs] may take when it runs again in a
/// fresh worker: 2 minutes, or ten times as long as it took before. A test
/// without a timeout, like a `testWidgets`, would wait there forever on what
/// never comes, and hold up the end of the run.
Duration rerunLimit(int? knownMs) {
  return Duration(milliseconds: max(120000, 10 * (knownMs ?? 0)));
}
