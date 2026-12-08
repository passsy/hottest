/// How a run shows its progress: a live view of the running workers in an
/// interactive terminal, one character per test elsewhere.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:hottest/src/analysis.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

abstract interface class Progress {
  /// [count] more tests are queued in [pool], expected to take [expected]
  /// summed up on its [workers].
  void queued(PoolId pool, int count, Duration expected, int workers);

  /// [worker] started the test [name] of [file].
  void started(WorkerId worker, String file, String name);

  /// [worker] does [what] with [file], which is no test.
  void busy(WorkerId worker, String file, String what);

  /// [expected] is what earlier runs took, zero when unknown.
  void finished(
    WorkerId worker,
    String file,
    String name,
    TestOutcome outcome,
    Duration took, {
    required PoolId pool,
    required Duration expected,
  });

  /// [worker] stopped without a result that counts, like a replay.
  void stopped(WorkerId worker);

  /// A line that stays, like a failure.
  void message(String line);

  /// What the run waits for while no test runs, null once it is done.
  /// Each pool of workers calls it, the last one done ends the wait.
  void waiting(String? what);

  /// The run ended. The live view disappears, the summary follows.
  void done();
}

/// The live view when stdout is a terminal that understands ANSI escapes and
/// no CI runs, the dots otherwise.
Progress createProgress({required int workers}) {
  if (!isInteractiveTerminal()) {
    return DotProgress(stdout);
  }
  return LiveProgress(stdout, workers: workers);
}

/// A human watches: stdout is a terminal that understands ANSI escapes,
/// and no CI runs.
bool isInteractiveTerminal() {
  return stdout.hasTerminal && stdout.supportsAnsiEscapes && !Platform.environment.containsKey('CI');
}

/// Says that [files] ran in one worker each while other workers had nothing
/// to do, colored for a terminal. [more] files were left out.
String sharedSetUpWarning(List<SharedSetUp> files, {int more = 0, required bool color}) {
  String paint(String code, String text) => color ? '$code$text$_reset' : text;
  final count = files.length + more;
  final title = count == 1 ? '1 file could not run in parallel' : '$count files could not run in parallel';
  final width = files.fold(0, (width, file) => max(width, '${file.path}:${file.line}'.length));
  return [
    paint('$_bold$_yellow', '⚠ $title'),
    '  Their tests share what is set up once, so each file ran in one worker',
    '  while other workers had nothing to do.',
    '',
    for (final file in files) '  ${paint(_cyan, '${file.path}:${file.line}'.padRight(width))}  ${file.description}',
    if (more > 0) paint(_dim, '  and $more more, --verbose lists them'),
    '',
    '  ${paint(_green, '✓')} ${paint(_dim, 'Fine for a resource the tests share on purpose, like a database.')}',
    '  ${paint(_cyan, '→')} ${paint(_dim, 'Otherwise set up in each test, and the file runs in parallel again.')}',
  ].join('\n');
}

/// The result of a run in one line, colored for a terminal.
String summaryLine({
  required int passed,
  required int failed,
  required int skipped,
  required Duration took,
  int flaky = 0,
  required int workers,
  required bool color,
}) {
  String paint(String code, String text) => color ? '$code$text$_reset' : text;
  return [
    if (failed > 0) paint(_red, '✗ $failed failed'),
    paint(_green, '✓ $passed passed'),
    if (skipped > 0) paint(_yellow, '○ $skipped skipped'),
    if (flaky > 0) paint(_yellow, '⚠ $flaky flaky'),
    paint(_dim, 'in ${formatDuration(took)} on $workers workers'),
  ].join('  ');
}

/// A test name in quotes, to tell it from the text around it.
String quoteTestName(String name) => '"$name"';

/// One character per test: `.` passed, `F` failed, `s` skipped.
///
/// A test that runs longer than [slowAfter] gets a line, and another one
/// each [slowAfter] after that, so a CI log that ends in a timeout names the
/// test that hangs.
class DotProgress implements Progress {
  DotProgress(this._out, {this.now = DateTime.now, this.slowAfter = const Duration(seconds: 30)})
    : _waiting = StatusLine(_out, live: false);

  final IOSink _out;

  /// The clock, which a test replaces.
  final DateTime Function() now;
  final Duration slowAfter;
  bool _wroteDots = false;

  /// The test each worker runs.
  final Map<WorkerId, _SlowTest> _running = {};
  Timer? _timer;
  final StatusLine _waiting;

  @override
  void queued(PoolId pool, int count, Duration expected, int workers) {}

  @override
  void started(WorkerId worker, String file, String name) => busy(worker, file, quoteTestName(name));

  @override
  void busy(WorkerId worker, String file, String what) {
    _running[worker] = _SlowTest(RunningTest(file: file, name: what, since: now()));
    _timer ??= Timer.periodic(const Duration(seconds: 1), (_) => reportSlow());
  }

  /// Prints the tests that run longer than [slowAfter], once per
  /// [slowAfter].
  void reportSlow() {
    final at = now();
    for (final MapEntry(key: worker, value: slow) in _running.entries.toList()) {
      final test = slow.test;
      final took = at.difference(test.since);
      if (took < slowAfter * (slow.lines + 1)) {
        continue;
      }
      _running[worker] = _SlowTest(test, lines: slow.lines + 1);
      message('⏳ still running after ${formatDuration(took)}: ${test.file} ${test.name} (worker $worker)');
    }
  }

  @override
  void finished(
    WorkerId worker,
    String file,
    String name,
    TestOutcome outcome,
    Duration took, {
    required PoolId pool,
    required Duration expected,
  }) {
    _running.remove(worker);
    _wroteDots = true;
    _out.write(switch (outcome) {
      TestOutcome.passed => '.',
      TestOutcome.failed || TestOutcome.flaky => 'F',
      TestOutcome.skipped => 's',
    });
  }

  @override
  void stopped(WorkerId worker) => _running.remove(worker);

  int _waiters = 0;

  @override
  void waiting(String? what) {
    _waiters += what == null ? -1 : 1;
    if (what != null) {
      _waiting.show(what);
    } else if (_waiters == 0) {
      _waiting.clear();
    }
  }

  @override
  void message(String line) {
    if (_wroteDots) {
      _out.writeln();
      _wroteDots = false;
    }
    _out.writeln(line);
  }

  @override
  void done() {
    _timer?.cancel();
    _waiting.clear();
    if (_wroteDots) {
      _out.writeln();
    }
  }
}

/// What hottest does before the first test runs, like compiling.
///
/// In an interactive terminal a spinner line that redraws in place, with
/// the time the step takes so far. Elsewhere a step gets a line of its own
/// once it takes [quietFor], so a fast run stays quiet and a log that ends
/// in a timeout says what hottest waited for.
class StatusLine {
  StatusLine(this._out, {bool? live, this.quietFor = const Duration(seconds: 2)})
    : _live = live ?? isInteractiveTerminal();

  final IOSink _out;
  final bool _live;
  final Duration quietFor;
  final Stopwatch _took = Stopwatch();
  String? _what;
  Timer? _timer;
  bool _drawn = false;
  bool _printed = false;

  /// Shows [what] until the next step or [clear].
  void show(String what) {
    _active = this;
    _what = what;
    _took
      ..reset()
      ..start();
    _printed = false;
    _timer ??= Timer.periodic(const Duration(milliseconds: 80), (_) => tick());
    tick();
  }

  /// Removes the line, before other output or the first test.
  void clear() {
    if (identical(_active, this)) {
      _active = null;
    }
    _timer?.cancel();
    _timer = null;
    _what = null;
    if (_drawn) {
      _out.write('\r\x1B[2K');
      _drawn = false;
    }
  }

  /// Erases the line for output in between, the next tick draws it again.
  void _interrupt() {
    if (_drawn) {
      _out.write('\r\x1B[2K');
      _drawn = false;
    }
  }

  /// Draws the line, or prints it once the step took [quietFor].
  void tick() {
    final what = _what;
    if (what == null) {
      return;
    }
    final took = _took.elapsed;
    if (_live) {
      final frame = _spinner[(took.inMilliseconds ~/ 80) % _spinner.length];
      final width = stdout.hasTerminal ? stdout.terminalColumns : 100;
      final line = truncate(' $_cyan$frame$_reset $what  $_dim${formatDuration(took)}$_reset', width - 1);
      _out.write('\r\x1B[2K$line');
      _drawn = true;
    } else if (!_printed && took >= quietFor) {
      _printed = true;
      _out.writeln('$what…');
    }
  }
}

/// The status line on screen, which [warn] steps around.
StatusLine? _active;

/// Writes [line] to stderr on a line of its own, also while a [StatusLine]
/// is drawn.
void warn(String line) {
  _active?._interrupt();
  stderr.writeln(line);
}

/// A progress bar and one line per worker with the test it runs, redrawn in
/// place. Failures are printed above it as they happen.
class LiveProgress implements Progress {
  LiveProgress(this._out, {required this.workers}) : _start = DateTime.now() {
    _out.write(_hideCursor);
    _timer = Timer.periodic(const Duration(milliseconds: 80), (_) => _render());
  }

  final IOSink _out;

  /// How many lines of running tests fit, at most.
  final int workers;

  Timer? _timer;
  final DateTime _start;
  final LiveState state = LiveState();
  int _drawnLines = 0;
  bool _isDone = false;

  @override
  void queued(PoolId pool, int count, Duration expected, int workers) {
    state.total += count;
    state.pools[pool] = PoolLoad(count: count, expected: expected, workers: workers);
  }

  /// Short labels for worker ids, 1, 2, 3 in the order they show up.
  final Map<WorkerId, int> _labels = {};

  @override
  void started(WorkerId worker, String file, String name) => busy(worker, file, quoteTestName(name));

  @override
  void busy(WorkerId worker, String file, String what) {
    final label = _labels.putIfAbsent(worker, () => _labels.length + 1);
    state.running[label] = RunningTest(file: file, name: what, since: DateTime.now());
  }

  @override
  void finished(
    WorkerId worker,
    String file,
    String name,
    TestOutcome outcome,
    Duration took, {
    required PoolId pool,
    required Duration expected,
  }) {
    state.running.remove(_labels[worker]);
    state.finish(outcome);
    state.pools[pool]?.finish(took: took, expected: expected);
    if (outcome == TestOutcome.failed) {
      message('$_red✗$_reset $_dim$file$_reset ${quoteTestName(name)} $_dim(${formatDuration(took)})$_reset');
    }
  }

  @override
  void stopped(WorkerId worker) => state.running.remove(_labels[worker]);

  int _waiters = 0;

  @override
  void waiting(String? what) {
    _waiters += what == null ? -1 : 1;
    if (what != null) {
      state.waiting = what;
    } else if (_waiters == 0) {
      state.waiting = null;
    }
  }

  @override
  void message(String line) {
    _clear();
    _out.writeln(line);
    _render();
  }

  @override
  void done() {
    if (_isDone) {
      return;
    }
    _isDone = true;
    _timer?.cancel();
    _clear();
    _out.write(_showCursor);
  }

  void _clear() {
    if (_drawnLines == 0) {
      return;
    }
    // Up to the first drawn line and clear everything below.
    _out.write('\r\x1B[${_drawnLines}A\x1B[J');
    _drawnLines = 0;
  }

  void _render() {
    if (_isDone) {
      return;
    }
    final width = stdout.hasTerminal ? stdout.terminalColumns : 100;
    final height = stdout.hasTerminal ? stdout.terminalLines : 40;
    final lines = renderLiveView(
      state,
      width: width,
      maxWorkerLines: min(workers, max(1, height - 4)),
      elapsed: DateTime.now().difference(_start),
      now: DateTime.now(),
    );
    _clear();
    _out.write('${lines.join('\n')}\n');
    _drawnLines = lines.length;
  }
}

/// What the live view shows.
class LiveState {
  int total = 0;
  int passed = 0;
  int failed = 0;
  int skipped = 0;

  /// The load of each pool of workers, by pool.
  final Map<PoolId, PoolLoad> pools = {};

  /// What each worker runs, by its label.
  final Map<int, RunningTest> running = {};

  /// What the run waits for while no test runs.
  String? waiting;

  int get done => passed + failed + skipped;

  void finish(TestOutcome outcome) {
    switch (outcome) {
      case TestOutcome.passed:
        passed++;
      case TestOutcome.failed || TestOutcome.flaky:
        failed++;
      case TestOutcome.skipped:
        skipped++;
    }
  }
}

/// The tests of one pool of workers, which only its workers can run.
class PoolLoad {
  PoolLoad({required this.count, required this.expected, required this.workers});

  final int count;
  final int workers;

  /// What earlier runs took for the queued tests, zero for a first run.
  final Duration expected;

  int done = 0;
  Duration expectedDone = Duration.zero;
  Duration took = Duration.zero;

  void finish({required Duration took, required Duration expected}) {
    done++;
    this.took += took;
    expectedDone += expected;
  }

  /// The work left on each worker. Without earlier timings, the tests left
  /// take as long as the finished ones on average.
  Duration? get left {
    if (done >= count) {
      return Duration.zero;
    }
    if (expected > Duration.zero) {
      final remaining = expected - expectedDone;
      if (remaining.isNegative) {
        return Duration.zero;
      }
      // Tests run slower or faster than last time, as fast as they did so
      // far in this run.
      final pace = expectedDone > Duration.zero ? took.inMicroseconds / expectedDone.inMicroseconds : 1.0;
      return remaining * pace ~/ workers;
    }
    if (done == 0) {
      return null;
    }
    return took * ((count - done) / done) ~/ workers;
  }
}

class RunningTest {
  const RunningTest({required this.file, required this.name, required this.since});

  final String file;
  final String name;
  final DateTime since;
}

/// A test [DotProgress] names while it runs too long.
class _SlowTest {
  const _SlowTest(this.test, {this.lines = 0});

  final RunningTest test;

  /// How many lines said that it still runs.
  final int lines;
}

const _spinner = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];

/// The lines of the live view, each at most [width] visible characters.
List<String> renderLiveView(
  LiveState state, {
  required int width,
  required int maxWorkerLines,
  required Duration elapsed,
  required DateTime now,
}) {
  final counts = <String>[
    '${state.done}/${state.total}',
    '$_green✓ ${state.passed}$_reset',
    if (state.failed > 0) '$_red✗ ${state.failed}$_reset' else '$_dim✗ 0$_reset',
    if (state.skipped > 0) '$_yellow○ ${state.skipped}$_reset',
    _dim + formatDuration(elapsed) + _reset,
  ];
  final left = _remaining(state);
  if (left != null) {
    counts.add('$_dim~${formatDuration(left)} left$_reset');
  }
  final summary = counts.join('  ');
  final barWidth = max(10, min(40, width - visibleLength(summary) - 12));
  final bar = progressBar(state.done, state.total, barWidth, failed: state.failed > 0);
  final header = ' ${_bold}hottest$_reset  $bar  $summary';

  // The longest running first, they are what a human waits for.
  final running = state.running.entries.toList()..sort((a, b) => a.value.since.compareTo(b.value.since));
  final frame = _spinner[(elapsed.inMilliseconds ~/ 80) % _spinner.length];
  final lines = [truncate(header, width)];
  for (final MapEntry(key: worker, value: test) in running.take(maxWorkerLines)) {
    final took = now.difference(test.since);
    final time = formatDuration(took);
    // A test that runs long stands out.
    final color = took > const Duration(seconds: 10) ? _yellow : _cyan;
    final prefix = ' $color$frame$_reset $_dim${worker.toString().padLeft(2)}$_reset  ';
    final room = width - visibleLength(prefix) - time.length - 2;
    final label = truncate('$_dim${test.file} ›$_reset ${test.name}', max(10, room));
    final padding = ' ' * max(1, room - visibleLength(label) + 1);
    lines.add('$prefix$label$padding$color$time$_reset');
  }
  if (running.length > maxWorkerLines) {
    lines.add('$_dim   and ${running.length - maxWorkerLines} more$_reset');
  }
  final waiting = state.waiting;
  if (running.isEmpty && waiting != null) {
    lines.add(truncate(' $_cyan$frame$_reset $_dim$waiting$_reset', width));
  }
  return lines;
}

/// The time left: the slowest pool, as tests can't move to the idle
/// workers of another pool. Null until every busy pool has an estimate.
Duration? _remaining(LiveState state) {
  if (state.done == 0 || state.done >= state.total) {
    return null;
  }
  var slowest = Duration.zero;
  for (final pool in state.pools.values) {
    final left = pool.left;
    if (left == null) {
      return null;
    }
    if (left > slowest) {
      slowest = left;
    }
  }
  return slowest;
}

/// A bar of [width] cells, green, or red once a test failed.
String progressBar(int done, int total, int width, {required bool failed}) {
  final fraction = total == 0 ? 0.0 : min(1.0, done / total);
  final filled = (fraction * width).floor();
  final color = failed ? _red : _green;
  final rest = width - filled;
  return '$color${'━' * filled}$_reset$_dim${'━' * rest}$_reset';
}

/// `850ms`, `12.3s` or `2m05s`.
String formatDuration(Duration duration) {
  if (duration < const Duration(seconds: 1)) {
    return '${duration.inMilliseconds}ms';
  }
  if (duration < const Duration(minutes: 1)) {
    return '${(duration.inMilliseconds / 1000).toStringAsFixed(1)}s';
  }
  final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
  return '${duration.inMinutes}m${seconds}s';
}

final _escape = RegExp(r'\x1B\[[0-9;]*[A-Za-z]');
final _escapeOrCharacter = RegExp(r'\x1B\[[0-9;]*[A-Za-z]|.', unicode: true, dotAll: true);

/// The length of [text] without ANSI escapes.
int visibleLength(String text) => text.replaceAll(_escape, '').runes.length;

/// [text] cut to [width] visible characters with an ellipsis, escapes kept.
String truncate(String text, int width) {
  if (visibleLength(text) <= width) {
    return text;
  }
  final buffer = StringBuffer();
  var visible = 0;
  for (final match in _escapeOrCharacter.allMatches(text)) {
    final token = match[0]!;
    if (token.startsWith('\x1B')) {
      buffer.write(token);
      continue;
    }
    if (visible == width - 1) {
      break;
    }
    buffer.write(token);
    visible++;
  }
  return '$buffer…$_reset';
}

const _reset = '\x1B[0m';
const _bold = '\x1B[1m';
const _dim = '\x1B[2m';
const _red = '\x1B[31m';
const _green = '\x1B[32m';
const _yellow = '\x1B[33m';
const _cyan = '\x1B[36m';
const _hideCursor = '\x1B[?25l';
const _showCursor = '\x1B[?25h';
