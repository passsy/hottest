import 'package:hottest/src/live_timeline.dart';
import 'package:hottest/src/test_report.dart';
import 'package:test/test.dart';

void main() {
  var ms = 0;
  late LiveTimeline timeline;
  setUp(() {
    ms = 0;
    timeline = LiveTimeline(now: () => ms);
  });

  void run(int slot, int took, [TestOutcome outcome = TestOutcome.passed]) {
    timeline.start(slot);
    ms += took;
    timeline.finish(slot, outcome, ms: took);
  }

  String row(int slot, {int width = 8}) => timeline.render(slot, width).replaceAll(RegExp(r'\x1B\[[0-9;]*m'), '');

  test('the mark of a test tells how long it took', () {
    run(0, 99);
    run(0, 100);
    run(0, 999);
    run(0, 1000);
    run(0, 2500);
    expect(row(0, width: 16), '╴─╴─╴──╴───╴    ');
  });

  test('the mark leaves out what ran before the test, like a tearDownAll', () {
    timeline.start(0);
    ms += 2000;
    timeline.finish(0, TestOutcome.passed, ms: 10);
    expect(row(0), '╴       ');
    expect(timeline.rate(0), 1);
  });

  test('the color tells the result, a running test has none', () {
    run(0, 1);
    run(0, 1, TestOutcome.skipped);
    run(0, 1, TestOutcome.failed);
    timeline.start(0);
    expect(timeline.render(0, 4), '\x1B[32m╴\x1B[0m\x1B[33m╴\x1B[0m\x1B[31m╴\x1B[0m╴\x1B[0m');
  });

  test('a running test grows, and time alone moves no other row', () {
    run(1, 50);
    timeline.start(0);
    expect(row(0), '╴       ');
    ms += 100;
    expect(row(0), '─╴      ');
    ms += 3000;
    expect(row(0), '────╴   ');
    expect(row(1), '╴       ');
    ms += 100000;
    expect(row(0), '───────╴');
    timeline.cancel(0);
    expect(row(0), '        ');
  });

  test('a full row drops the oldest tests', () {
    run(0, 3000);
    for (var i = 0; i < 6; i++) {
      run(0, 10);
    }
    expect(row(0), '─╴╴╴╴╴╴╴');
    for (var i = 0; i < 100; i++) {
      run(0, 10);
    }
    expect(row(0, width: LiveTimeline.maxWidth), '╴' * LiveTimeline.maxWidth);
  });

  test('the rate counts the tests of the last second', () {
    for (var i = 0; i < 100; i++) {
      run(0, 20);
    }
    expect(timeline.rate(0), 50);
    ms += 1000;
    expect(timeline.rate(0), 0);
  });

  test('a long mark caps at the widest row and old timestamps expire during finish', () {
    timeline.start(0);
    ms += 100000;
    expect(row(0, width: LiveTimeline.maxWidth), '${'─' * (LiveTimeline.maxWidth - 1)}╴');
    timeline.finish(0, TestOutcome.passed, ms: 100000);
    for (var i = 0; i < 200; i++) {
      run(1, 50);
    }
    expect(timeline.rate(1), 20);
  });
}
