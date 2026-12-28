import 'dart:collection';
import 'dart:math';

import 'package:hottest/src/test_report.dart';

/// The latest tests of each worker slot, one mark per test. A row only moves
/// when its own worker does something.
///
/// A new run (including each watch rerun) starts with an empty timeline.
class LiveTimeline {
  LiveTimeline({int Function()? now}) : _now = now ?? _clock();

  static int Function() _clock() {
    final clock = Stopwatch()..start();
    return () => clock.elapsedMilliseconds;
  }

  final int Function() _now;
  final _lanes = <int, _Lane>{};

  /// The widest a row can be, and so the most marks it needs.
  static const maxWidth = 40;

  _Lane _lane(int slot) => _lanes.putIfAbsent(slot, _Lane.new);

  void start(int slot) => _lane(slot).start = _now();

  void cancel(int slot) => _lane(slot).start = null;

  /// [ms] is how long the test itself took. The time since [start] also has the
  /// tearDownAll before it.
  void finish(int slot, TestOutcome outcome, {required int ms}) {
    final lane = _lane(slot);
    final now = _now();
    lane.marks.add((cells: _mark(ms), color: _colorOf(outcome)));
    if (lane.marks.length > maxWidth) {
      lane.marks.removeAt(0);
    }
    lane.start = null;
    lane.finishedAt.addLast(now);
    _pruneFinished(lane, now);
  }

  /// How many tests finished in the last second.
  int rate(int slot) {
    final lane = _lane(slot);
    _pruneFinished(lane, _now());
    return lane.finishedAt.length;
  }

  static void _pruneFinished(_Lane lane, int now) {
    final since = now - 1000;
    while (lane.finishedAt.isNotEmpty && lane.finishedAt.first <= since) {
      lane.finishedAt.removeFirst();
    }
  }

  /// Half a dash below 100 ms, a dash more from there, and another for each
  /// second. The half one at the end sets it apart from the next test.
  static String _mark(int ms) => ms < 100 ? '╴' : '${'─' * min(ms ~/ 1000 + 1, maxWidth - 1)}╴';

  static String _colorOf(TestOutcome outcome) => switch (outcome) {
    TestOutcome.passed => '\x1B[32m',
    TestOutcome.skipped => '\x1B[33m',
    TestOutcome.failed || TestOutcome.flaky => '\x1B[31m',
  };

  /// The latest marks that fit into [width] cells, from the left. The running
  /// test comes last, without a color as its result is open.
  String render(int slot, int width) {
    final lane = _lane(slot);
    final marks = [...lane.marks, if (lane.start case final start?) (cells: _mark(_now() - start), color: '')];
    var left = width;
    final row = <String>[];
    for (final (:cells, :color) in marks.reversed) {
      if (left <= 0) {
        break;
      }
      final visible = cells.substring(max(0, cells.length - left));
      left -= visible.length;
      row.add('$color$visible\x1B[0m');
    }
    return row.reversed.join() + ' ' * left;
  }
}

class _Lane {
  final marks = <({String cells, String color})>[];
  final finishedAt = Queue<int>();

  /// When the running test started.
  int? start;
}
