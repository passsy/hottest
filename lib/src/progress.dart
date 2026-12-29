/// How a run shows its progress: a live view of the running workers in an
/// interactive terminal, a log elsewhere.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:hottest/src/live_timeline.dart';
import 'package:hottest/src/report/failure_logs.dart';
import 'package:hottest/src/resource_monitor.dart';
import 'package:hottest/src/run/result.dart';
import 'package:hottest/src/run/worker_pool.dart';
import 'package:hottest/src/run/worker_process.dart';
import 'package:hottest/src/test_report.dart';

abstract interface class Progress {
  /// [count] more tests are queued in [pool], expected to take [expected]
  /// summed up on its [workers].
  void queued(PoolId pool, int count, Duration expected, int workers);

  /// [worker] started the test [name] of [file].
  void started(WorkerId worker, String file, String name, {required Duration expected});

  /// [worker] does [what] with [file], which is no test.
  void busy(WorkerId worker, String file, String what);

  /// [expected] is what earlier runs took, zero when unknown. [errors] say
  /// why a failed test failed. [failureLog] is the path of the log file with
  /// them, null when there is none, as in the log of CI. [occurrence] tells
  /// tests with the same name apart, see [nameOccurrences].
  void finished(
    WorkerId worker,
    String file,
    String name,
    TestOutcome outcome,
    Duration took, {
    required PoolId pool,
    required Duration expected,
    List<String> errors = const [],
    String? failureLog,
    int occurrence = 0,
  });

  /// Prints what became of a test after it [finished], above the live view
  /// with the path of its [failureLog]: a recheck, or a tearDownAll that timed
  /// out. [errors] say why it failed again.
  void rechecked(
    String file,
    String name, {
    required String status,
    Duration? took,
    required bool flaky,
    List<String> errors = const [],
    String? failureLog,
    int occurrence = 0,
  });

  /// The tests run on [to] workers instead of [from], because of [why].
  void scaled(int from, int to, String why);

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
/// no CI runs, a log otherwise.
Progress createProgress({required int workers, bool timeline = false, bool watch = false}) {
  if (!isInteractiveTerminal()) {
    if (watch || printsShortLog) {
      return ShortLogProgress(stdout, known: watch ? knownFailures : null, printsErrors: !printsShortLog);
    }
    return LogProgress(stdout);
  }
  final progress = LiveProgress(stdout, workers: workers);
  if (timeline) progress.state.timeline = LiveTimeline();
  return progress;
}

/// `--live=log`: print the log of CI also elsewhere.
bool printsLog = false;

// Some CI systems set only their own marker. Their logs must include the
// errors, as the machine with the failure files can be gone after the job.
final _onCI = const [
  'CI',
  'TF_BUILD',
  'TEAMCITY_VERSION',
  'JENKINS_URL',
  'CODEBUILD_BUILD_ID',
].any(Platform.environment.containsKey);

/// A local script or coding agent reads the redirected output.
bool get printsShortLog => !printsLog && !stdout.hasTerminal && !_onCI;

/// A human watches: stdout is a terminal that understands ANSI escapes,
/// no CI runs, and `--live=log` didn't ask for the log.
bool isInteractiveTerminal() {
  return !printsLog && stdout.hasTerminal && stdout.supportsAnsiEscapes && !_onCI;
}

/// The result of a run in one line, colored for a terminal.
String summaryLine({
  required int passed,
  required int failed,
  required int skipped,
  required Duration took,
  int flaky = 0,
  int? workers,
  required bool color,
}) {
  String paint(String code, String text) => color ? '$code$text$_reset' : text;
  return [
    if (failed > 0) paint(_red, '✗ $failed failed'),
    paint(_green, '✓ $passed passed'),
    if (skipped > 0) paint(_yellow, '○ $skipped skipped'),
    if (flaky > 0) paint(_yellow, '⚠ $flaky flaky'),
    paint(_dim, 'in ${formatDuration(took)}${workers == null ? '' : ' on $workers workers'}'),
  ].join('  ');
}

/// What is known once all tests ran, before the [failed] ones run again alone.
String resultBeforeReruns({
  required int passed,
  required int failed,
  required int skipped,
  required Duration took,
  required bool color,
}) {
  final counts = summaryLine(passed: passed, failed: failed, skipped: skipped, took: took, color: color);
  final next = failed == 1
      ? 'now running the failed test alone to see if it is flaky'
      : 'now running the $failed failed tests alone to find flaky ones';
  return 'Result: $counts, $next (--isolation=test skips this)';
}

/// A test name in quotes, to tell it from the text around it.
String quoteTestName(String name) => '"$name"';

String _indentError(String error) =>
    error.trimRight().split('\n').map((line) => line.isEmpty ? '' : '  $line').join('\n');

/// The log of CI, where nothing redraws in place.
///
/// Each second a line with how many tests finished, failed and run, when
/// that changed. Failures with their errors as they happen, and when the
/// workers scale. A test that runs longer than [slowAfter] gets a line, and
/// another each [slowEvery], so a log that ends in a timeout names the test
/// that hangs.
class LogProgress implements Progress {
  LogProgress(
    this._out, {
    this.now = DateTime.now,
    this.slowAfter = const Duration(seconds: 20),
    this.slowEvery = const Duration(seconds: 10),
    Duration interval = const Duration(seconds: 1),
  }) : _waiting = StatusLine(_out, live: false) {
    _start = now();
    _timer = Timer.periodic(interval, (_) => tick());
  }

  final IOSink _out;

  /// The clock, which a test replaces.
  final DateTime Function() now;
  final Duration slowAfter;
  final Duration slowEvery;
  late final DateTime _start;
  late final Timer _timer;
  final StatusLine _waiting;

  /// The counts, and the pools for the time left.
  final LiveState _state = LiveState();

  /// What the cores and memory of the machine hold, when measured.
  double? cpuCapacity;
  ResourceSample? Function()? resources;

  /// The worker processes, and how many of them automatic scaling paused.
  ({int live, int parked})? Function()? workers;

  /// The counts of the last line, to print only what changed. CPU and
  /// memory change with each sample, they alone don't make a line.
  String? _lastCounts;

  /// The test each worker runs.
  final Map<WorkerId, _SlowTest> _running = {};

  @override
  void queued(PoolId pool, int count, Duration expected, int workers) {
    _state.total += count;
    _state.pools[pool] = PoolLoad(count: count, expected: expected, workers: workers);
  }

  @override
  void started(WorkerId worker, String file, String name, {Duration expected = Duration.zero}) {
    _running[worker] = _SlowTest(
      RunningTest(file: file, name: quoteTestName(name), since: now()),
      expected: expected,
    );
  }

  @override
  void busy(WorkerId worker, String file, String what) {
    _running[worker] = _SlowTest(RunningTest(file: file, name: what, since: now()));
  }

  /// The line of the second and the tests that run long.
  void tick() {
    reportCounts();
    reportSlow();
  }

  /// How many tests finished, failed and run, with the time left, the
  /// workers, CPU and memory, unless the counts are what the last line said.
  void reportCounts() {
    if (_state.total == 0 && _running.isEmpty) {
      return;
    }
    final workers = this.workers?.call();
    final counts = [
      '${_state.done}/${_state.total} done, ${_state.failed} failed, ${_running.length} running',
      if (workers != null)
        '${workers.live} ${workers.live == 1 ? 'worker' : 'workers'}${workers.parked > 0 ? ' (${workers.parked} parked)' : ''}',
    ].join('  ');
    if (counts == _lastCounts) {
      return;
    }
    _lastCounts = counts;
    final left = _remaining(_state);
    final sample = resources?.call();
    final capacity = cpuCapacity;
    message(
      [
        counts,
        if (left != null) '~${formatDuration(left)} left',
        if (sample != null && capacity != null)
          '${formatCpu(sample.cpuCores + sample.coordinatorCpuCores, capacity)} cores${_machine(sample, capacity)}',
        if (sample != null) '${formatRamGb(sample.rssBytes + sample.coordinatorRssBytes)} GB',
        if (sample?.availableMemoryBytes case final free?) '${formatRamGb(free)} GB free',
        '(${formatDuration(now().difference(_start))})',
      ].join('  '),
    );
  }

  /// When a test that should take [expected] runs long.
  Duration slowFrom(Duration expected) => slowAfter;

  /// Prints the tests that run longer than [slowFrom], again each
  /// [slowEvery].
  void reportSlow() {
    final at = now();
    for (final MapEntry(key: worker, value: slow) in _running.entries.toList()) {
      final test = slow.test;
      final took = at.difference(test.since);
      if (took < slowFrom(slow.expected) + slowEvery * slow.lines) {
        continue;
      }
      _running[worker] = _SlowTest(test, expected: slow.expected, lines: slow.lines + 1);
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
    List<String> errors = const [],
    String? failureLog,
    int occurrence = 0,
  }) {
    _running.remove(worker);
    _state.finish(outcome);
    _state.pools[pool]?.finish(took: took, expected: expected);
    if (outcome == TestOutcome.failed || outcome == TestOutcome.flaky) {
      reportFailure(file, name, took, errors, failureLog);
    }
  }

  void reportFailure(String file, String name, Duration took, List<String> errors, String? failureLog) {
    message('✗ $file ${quoteTestName(name)} (${formatDuration(took)})');
    printErrors(errors);
  }

  void printErrors(List<String> errors) {
    for (final error in errors) {
      message(_indentError(error));
    }
  }

  @override
  void rechecked(
    String file,
    String name, {
    required String status,
    Duration? took,
    required bool flaky,
    List<String> errors = const [],
    String? failureLog,
    int occurrence = 0,
  }) {}

  @override
  void scaled(int from, int to, String why) => message('workers $from → $to, $why');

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
  void message(String line) => _out.writeln(line);

  @override
  void done() {
    _timer.cancel();
    _waiting.clear();
    reportCounts();
  }
}

/// The log in a pipe or file, which scripts and coding agents read.
///
/// A failure is its name and its log file, which has the errors and output,
/// and also its errors when it has no log file or [printsErrors] is true.
/// Counts come only every thirty seconds. The end of a run is up to the
/// caller, `--watch` says `done:`.
class ShortLogProgress extends LogProgress {
  ShortLogProgress(super._out, {super.now, KnownFailures? known, this.printsErrors = false})
    : _known = known ?? KnownFailures(),
      super(
        interval: const Duration(seconds: 30),
        slowAfter: const Duration(seconds: 30),
        slowEvery: const Duration(seconds: 30),
      );

  /// Print the errors also when a log file has them, as the reader may be on
  /// another machine.
  final bool printsErrors;

  /// A test that always takes long is no news.
  @override
  Duration slowFrom(Duration expected) => expected * 2 > slowAfter ? expected * 2 : slowAfter;

  final KnownFailures _known;

  // What this run found out about the failures from before, by file.
  final _fixed = <String, int>{};
  final _stillFailing = <String, Set<String>>{};
  final _new = <String, Set<String>>{};

  // The failures from before that did not run again yet, by file.
  late final Map<String, Set<String>> _open = {
    for (final MapEntry(key: file, value: names) in _known.byFile.entries) file: {...names},
  };

  static void _removeName(Map<String, Set<String>> byFile, String file, String name) {
    final names = byFile[file];
    if (names != null) {
      names.remove(name);
      if (names.isEmpty) {
        byFile.remove(file);
      }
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
    List<String> errors = const [],
    String? failureLog,
    int occurrence = 0,
  }) {
    super.finished(
      worker,
      file,
      name,
      outcome,
      took,
      pool: pool,
      expected: expected,
      errors: errors,
      failureLog: failureLog,
      occurrence: occurrence,
    );
    final key = testKey(name, occurrence);
    final open = _open[file];
    final wasFailing = open?.remove(key) ?? false;
    if (outcome == TestOutcome.failed) {
      (_known.byFile[file] ??= {}).add(key);
      ((wasFailing ? _stillFailing : _new)[file] ??= {}).add(key);
    } else if (wasFailing) {
      _removeName(_known.byFile, file, key);
      if (outcome == TestOutcome.passed) {
        _fixed.update(file, (it) => it + 1, ifAbsent: () => 1);
      }
    }
    if (open != null && open.isEmpty) {
      _open.remove(file);
      _reportFixed(file);
    }
  }

  /// Right away, the slowest test of the run can take minutes longer.
  void _reportFixed(String file) {
    if (_fixed.remove(file) case final count?) {
      message('fixed: $count in $file');
    }
  }

  @override
  void reportCounts() {
    // Once all are done only failed tests run again, which the result says.
    if (_state.done == _state.total) {
      return;
    }
    final left = _remaining(_state);
    message(
      '${_state.done}/${_state.total} done, ${_state.failed} failed, ${_running.length} running'
      '${left == null ? '' : '  ~${formatDuration(left)} left'}  (${formatDuration(now().difference(_start))})',
    );
  }

  @override
  void reportFailure(String file, String name, Duration took, List<String> errors, String? failureLog) {
    final line = lineInFile(file, errors);
    message('✗ $file${line == null ? '' : ':$line'} ${quoteTestName(name)} (${formatDuration(took)})');
    if (printsErrors || failureLog == null) {
      printErrors(errors);
    }
    if (failureLog != null) {
      message('  $failureLog');
    }
  }

  @override
  void rechecked(
    String file,
    String name, {
    required String status,
    Duration? took,
    required bool flaky,
    List<String> errors = const [],
    String? failureLog,
    int occurrence = 0,
  }) {
    if (flaky) {
      final key = testKey(name, occurrence);
      _removeName(_known.byFile, file, key);
      _removeName(_new, file, key);
      _removeName(_stillFailing, file, key);
    }
    final line = lineInFile(file, errors);
    final test = '$file${line == null ? '' : ':$line'} ${quoteTestName(name)}';
    final duration = took == null ? '' : ' (${formatDuration(took)})';
    message('${flaky ? '⚠' : '✗'} $test $status$duration');
    if (printsErrors) {
      printErrors(errors);
    }
    if (failureLog != null) {
      message('  $failureLog');
    }
  }

  @override
  void scaled(int from, int to, String why) {}

  @override
  void done() {
    _timer.cancel();
    _waiting.clear();
    [..._fixed.keys].forEach(_reportFixed);
    if (_known.hasRun) {
      for (final (what, byFile) in [('still failing', _stillFailing), ('new failures', _new)]) {
        if (byFile.isNotEmpty) {
          final rest = byFile.length - 5;
          final more = rest > 0 ? ' and $rest more ${rest == 1 ? 'file' : 'files'}' : '';
          message('$what: ${byFile.entries.take(5).map((it) => '${it.value.length} in ${it.key}').join(', ')}$more');
        }
      }
    }
    _known.hasRun = true;
  }
}

/// The tests whose last result is a failure, by their [testKey] in the file.
class KnownFailures {
  final byFile = <String, Set<String>>{};

  /// Whether there was a run at all, before it every failure is a new one.
  bool hasRun = false;

  /// Drops failures for tests that are no longer declared, but for those of
  /// [unloaded] files, which can load again.
  void retainTests(List<Declaration> tests, {Set<String> unloaded = const {}}) {
    final declared = <String, Set<String>>{};
    final occurrences = nameOccurrences([for (final test in tests) test.name]);
    for (final (index, test) in tests.indexed) {
      (declared[test.file] ??= {}).add(testKey(test.testName, occurrences[index]));
    }
    byFile.removeWhere((file, failed) {
      if (unloaded.contains(file)) {
        return false;
      }
      final current = declared[file];
      if (current == null) {
        return true;
      }
      failed.retainAll(current);
      return failed.isEmpty;
    });
  }
}

/// Those of this `--watch`, also of the sessions before a restart.
final knownFailures = KnownFailures();

/// The line of [file] closest to where [errors] happened, from their stack
/// traces.
String? lineInFile(String file, List<String> errors) {
  final path = RegExp.escape(file.replaceAll(r'\', '/'));
  final text = errors.join('\n').replaceAll(r'\', '/');
  return RegExp('(?:^|[/(\\s])$path[ :]+(\\d+)', multiLine: true).firstMatch(text)?[1];
}

/// What hottest does before the first test runs, like compiling.
///
/// In an interactive terminal a spinner line that redraws in place, with
/// the time the step takes so far. Elsewhere a step gets a line with what it
/// took once it ends, and one more once it takes [quietFor], so a log that
/// ends in a timeout says what hottest waited for. With [onlySlow], a quicker
/// step gets no line.
class StatusLine {
  StatusLine(this._out, {bool? live, this.onlySlow = false, this.quietFor = const Duration(seconds: 2)})
    : _live = live ?? isInteractiveTerminal();

  final IOSink _out;
  final bool _live;
  final bool onlySlow;
  final Duration quietFor;
  final Stopwatch _took = Stopwatch();
  String? _what;
  Timer? _timer;
  bool _drawn = false;
  bool _printed = false;

  /// Shows [what] until the next step or [clear].
  void show(String what) {
    _ended();
    _active = this;
    _what = what;
    _took
      ..reset()
      ..start();
    _printed = false;
    _timer ??= Timer.periodic(const Duration(milliseconds: 80), (_) => tick());
    tick();
  }

  /// What the current step does, now that it is known better, as where a
  /// compile gets its kernel from.
  void describe(String what) {
    if (_what != null) {
      _what = what;
    }
  }

  /// A line in a log only, the live line shows the steps.
  void note(String line) {
    if (!_live && !onlySlow) {
      _out.writeln(line);
    }
  }

  /// In a log, what the step took.
  void _ended() {
    final what = _what;
    if (!_live && what != null && (!onlySlow || _printed || _took.elapsed >= quietFor)) {
      _out.writeln('$what: ${formatDuration(_took.elapsed)}');
    }
  }

  /// Removes the line, before other output or the first test.
  void clear() {
    _ended();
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

/// The live view on screen, which [warn] prints above.
LiveProgress? _liveView;

/// Writes [line] to stderr on a line of its own, also while a [StatusLine]
/// is drawn. Above a [LiveProgress] it goes to the output of the view, which
/// would erase it otherwise.
void warn(String line) {
  if (_liveView case final view?) {
    view.message(line);
    return;
  }
  _active?._interrupt();
  final prompt = _visiblePrompt?..hide();
  stderr.writeln(line);
  prompt?.show(prompt._text);
}

/// Removes what is only on screen for now, before the process ends in the
/// middle of it.
void clearScreen() {
  _active?.clear();
  _visiblePrompt?.hide();
  _liveView?.done();
}

/// The prompt on screen, which [warn] steps around.
WatchPrompt? _visiblePrompt;

/// What `--watch` shows while it waits for changes. In a terminal it is gone
/// once something happens, a log gets it once.
class WatchPrompt {
  WatchPrompt(this._out, {bool? live, int Function()? columns})
    : _live = live ?? isInteractiveTerminal(),
      _columns = columns ?? (() => stdout.terminalColumns);

  final IOSink _out;
  final bool _live;
  final int Function() _columns;
  String _text = '';
  bool _isPrinted = false;

  // What Enter ended below the prompt, the terminal echoes it.
  final List<String> _typed = [];

  bool get _isVisible => identical(_visiblePrompt, this);

  void show(String text) {
    if (_live ? _isVisible : _isPrinted) {
      return;
    }
    _isPrinted = true;
    _text = text;
    if (_live) {
      _visiblePrompt = this;
      // What the user typed so far may be on this line.
      _out.write('\r\x1B[2K');
    }
    _out.writeln(text);
  }

  /// Notes a [line] that the terminal echoed.
  void typed(String line) {
    if (_isVisible) {
      _typed.add(line);
    }
  }

  /// Removes the prompt and what was typed below it.
  void hide() {
    if (!_isVisible) {
      return;
    }
    _visiblePrompt = null;
    int columns;
    try {
      columns = _columns();
    } on StdoutException {
      columns = 0;
    }
    final rows = [_text, ..._typed].fold(0, (sum, it) => sum + terminalRows(it, columns));
    _typed.clear();
    _out.write('\r\x1B[${rows}A\x1B[J');
  }

  /// Writes [line] above the prompt, or above the live view of a run.
  void log(String line) {
    if (_live) {
      if (_liveView case final view?) {
        view.message(line);
        return;
      }
    }
    final wasVisible = _isVisible;
    hide();
    _out.writeln(line);
    if (wasVisible) {
      show(_text);
    }
  }
}

/// A progress bar and one line per worker with the test it runs, redrawn in
/// place. Failures are printed above it as they happen.
class LiveProgress implements Progress {
  LiveProgress(this._out, {required this.workers}) : _start = DateTime.now() {
    _liveView = this;
    _out.write(_hideCursor);
    _timer = Timer.periodic(const Duration(milliseconds: 200), (_) => _render());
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

  @override
  void started(WorkerId worker, String file, String name, {Duration expected = Duration.zero}) {
    state.running[worker.value] = RunningTest(file: file, name: quoteTestName(name), since: DateTime.now());
  }

  @override
  void busy(WorkerId worker, String file, String what) {
    state.running[worker.value] = RunningTest(file: file, name: what, since: DateTime.now(), recheck: true);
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
    List<String> errors = const [],
    String? failureLog,
    int occurrence = 0,
  }) {
    stopped(worker);
    state.finish(outcome);
    state.pools[pool]?.finish(took: took, expected: expected);
    if (outcome == TestOutcome.failed) {
      final header = '$_red✗$_reset $_dim$file$_reset ${quoteTestName(name)} $_dim(${formatDuration(took)})$_reset';
      message(
        [header, if (failureLog != null) '  $_dim$failureLog$_reset' else ...errors.map(_indentError)].join('\n'),
      );
    }
  }

  @override
  void rechecked(
    String file,
    String name, {
    required String status,
    Duration? took,
    required bool flaky,
    List<String> errors = const [],
    String? failureLog,
    int occurrence = 0,
  }) {
    final badge = flaky ? '$_yellow⚠ $status$_reset' : '$_red✗$_reset';
    final details = [if (!flaky) status, if (took != null) formatDuration(took)];
    final detail = details.isEmpty ? '' : ' $_dim(${details.join(', ')})$_reset';
    final header = '$badge $_dim$file$_reset ${quoteTestName(name)}$detail';
    message(failureLog == null ? header : '$header\n  $_dim$failureLog$_reset');
  }

  @override
  void scaled(int from, int to, String why) =>
      state.lastScaling = (text: 'workers $from → $to, $why', at: DateTime.now());

  @override
  void stopped(WorkerId worker) {
    state.running.remove(worker.value);
  }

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
    if (identical(_liveView, this)) {
      _liveView = null;
    }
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
      width: max(1, width - 1),
      maxWorkerLines: min(workers, max(1, height - 4)),
      height: max(1, height - 1),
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

  LiveTimeline? timeline;
  final fileTotals = <String, int>{};
  final fileDone = <String, int>{};

  /// How many tests of a file each worker slot finished.
  final slotDone = <({int slot, String file}), int>{};

  void finishTest(int slot, String file, TestOutcome outcome, {required int ms}) {
    timeline?.finish(slot, outcome, ms: ms);
    fileDone[file] = (fileDone[file] ?? 0) + 1;
    final own = (slot: slot, file: file);
    slotDone[own] = (slotDone[own] ?? 0) + 1;
  }

  double? cpuCapacity;
  ResourceSample? Function()? resources;
  List<WorkerRow> Function()? snapshot;

  /// What each worker runs, by its process's worker id.
  final Map<int, RunningTest> running = {};

  /// What the run waits for while no test runs.
  String? waiting;

  /// The last time the number of workers changed, and why.
  ({String text, DateTime at})? lastScaling;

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
  const RunningTest({required this.file, required this.name, required this.since, this.recheck = false});

  final String file;
  final String name;
  final DateTime since;
  final bool recheck;
}

/// A test [LogProgress] names while it runs too long.
class _SlowTest {
  const _SlowTest(this.test, {this.expected = Duration.zero, this.lines = 0});

  final RunningTest test;

  /// How long it took before, zero when unknown.
  final Duration expected;

  /// How many lines said that it still runs.
  final int lines;
}

const _spinner = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];

/// A test that runs longer stands out.
bool _isSlow(Duration took) => took > const Duration(seconds: 5);

const _slowNote = ' (slow)';

/// The lines of the live view, each at most [width] columns.
List<String> renderLiveView(
  LiveState state, {
  required int width,
  required int maxWorkerLines,
  required Duration elapsed,
  required DateTime now,
  int height = 40,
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

  if (state.snapshot != null && width >= 48 && height >= 5) {
    final title = visibleLength(header) <= width ? header : summary;
    return _workerTable(state, title, width, height, now);
  }

  // The longest running first, they are what a human waits for.
  final running = state.running.entries.toList()..sort((a, b) => a.value.since.compareTo(b.value.since));
  final frame = _spinner[(elapsed.inMilliseconds ~/ 80) % _spinner.length];
  final lines = [truncate(header, width)];
  for (final MapEntry(key: worker, value: test) in running.take(maxWorkerLines)) {
    final took = now.difference(test.since);
    final time = formatDuration(took);
    final slow = _isSlow(took);
    final color = slow ? _yellow : '';
    final prefix = ' $_cyan$frame$_reset $_dim${worker.toString().padLeft(2)}$_reset  ';
    final room = width - visibleLength(prefix) - time.length - 2;
    final note = slow && room - _slowNote.length >= 10 ? '$_yellow$_dim$_slowNote' : '';
    final clean = test.name.replaceAll(_lineBreaks, ' ');
    final name = truncate('$_dim${test.file} ›$_reset $color$clean', max(10, room - visibleLength(note)));
    final label = '$name$note$_reset';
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
  return lines.take(height).map((line) => truncate(line, width)).toList();
}

final _lineBreaks = RegExp(r'[\r\n\t]');
final _pathSeparator = RegExp(r'[/\\]');

/// Position in the list is the stable slot. The worker id changes on restart.
class WorkerRow {
  const WorkerRow(this.id, this.status);

  final int id;
  final String status;
}

String formatCpu(double cores, double capacity) => '${cores.toStringAsFixed(1)}/${formatCores(capacity)}';

/// Like `18`, or `2.5` in a container with a limit.
String formatCores(double capacity) {
  final rounded = (capacity * 1000).round() / 1000;
  return '${rounded == rounded.truncate() ? rounded.toInt() : rounded}';
}

/// How busy the whole machine is, also with other apps and the processes that
/// tests start. Empty where that is unknown.
String _machine(ResourceSample sample, double? capacity) {
  final cores = sample.recentSystemCpuCores;
  return cores == null || capacity == null ? '' : ' (machine ${formatShare(cores / capacity)})';
}

String formatShare(double share) => '${(share * 100).round()}%';

String formatRamGb(int bytes) => (bytes / 1e9).toStringAsFixed(2);

List<String> _workerTable(LiveState state, String title, int width, int height, DateTime now) {
  final rows = [...state.snapshot!()];
  final ids = rows.map((row) => row.id).toSet();
  // A failure recheck can start an extra process outside the normal slots.
  for (final id in state.running.keys) {
    if (!ids.contains(id)) rows.add(WorkerRow(id, 'recheck'));
  }
  final sample = state.resources?.call();
  final capacity = state.cpuCapacity;
  String cpu(double cores) => capacity == null ? '—' : formatCpu(cores, capacity);
  final cpuWidth = max(7, cpu(capacity ?? 0).length);
  String total(String machine) => sample == null
      ? 'CPU —  RSS —'
      : 'CPU ${cpu(sample.cpuCores + sample.coordinatorCpuCores)}$machine  RSS ${formatRamGb(sample.rssBytes + sample.coordinatorRssBytes)} GB';
  final statuses = <String, int>{};
  for (final row in rows) {
    final status = state.running.containsKey(row.id) ? 'busy' : row.status;
    statuses[status] = (statuses[status] ?? 0) + 1;
  }
  final counts = [
    for (final status in ['busy', 'idle', 'parked', 'starting', 'stopping', 'off'])
      if (statuses[status] case final count?) '$count $status',
  ].join('  ');
  String totalLine(String machine) => ' Total $_cyan${total(machine)}$_reset  $_dim$counts$_reset';
  final wide = totalLine(sample == null ? '' : _machine(sample, capacity));
  final lines = [title, if (visibleLength(wide) <= width) wide else totalLine('')];
  if (state.lastScaling case (:final text, :final at) when now.difference(at) < const Duration(seconds: 10)) {
    // On a line of its own where it does not fit, unless that hides a worker.
    if (visibleLength(lines.last) + 2 + text.length <= width) {
      lines.last += '  $_dim$text$_reset';
    } else if (height >= 6) {
      lines.add(' $_dim$text$_reset');
    }
  }
  // Index before filtering so a surviving worker keeps its label and history.
  final slots = rows.indexed.where((slot) => slot.$2.status != 'off').toList();
  if (slots.isEmpty) return lines.map((line) => truncate(line, width)).toList();

  final timeline = width >= 54 ? state.timeline : null;
  final age = width >= (timeline == null ? 64 : 116);
  final fractionVisible = timeline == null || width >= 72;
  final barWidth = timeline == null ? min(24, max(5, width ~/ 3 - 13)) : ((width - 51) ~/ 2).clamp(6, 12);
  // Fixed columns include the spaces between fields. At narrow widths keep
  // the file bar and omit the numeric fraction before shrinking the lane.
  final fixed = 4 + 5 + cpuWidth + 5 + 5 + (fractionVisible ? 10 : 0) + (age ? 7 : 0) + (timeline == null ? 0 : 6);
  final free = width - fixed - barWidth;
  // Enough for most names with the note that a test is slow.
  final targetFileWidth = (width ~/ 4).clamp(8, 36);
  final laneWidth = timeline == null ? 0 : (free - targetFileWidth).clamp(8, LiveTimeline.maxWidth);
  final fileWidth = free - laneWidth;
  final axis = timeline == null ? '' : ' ${'LATEST'.padRight(laneWidth)}';
  String field(String value, int size) {
    final text = truncate(value, size);
    return text + ' ' * max(0, size - visibleLength(text));
  }

  lines.add(
    '$_dim  ID$axis ${field('FILE', fileWidth)} ${field('DONE', barWidth)}'
    '${fractionVisible ? '     TESTS' : ''}  LEFT${timeline == null ? '' : '  T/s'} ${'CPU'.padLeft(cpuWidth)}    GB${age ? '    AGE' : ''}$_reset',
  );

  final available = height - lines.length;
  final overflow = slots.length > available;
  final limit = overflow ? available - 1 : slots.length;
  if (overflow) {
    // Keep active work visible even when the last slots outlive the first.
    slots.sort((a, b) {
      final first = state.running.containsKey(a.$2.id);
      final second = state.running.containsKey(b.$2.id);
      return first == second
          ? a.$1.compareTo(b.$1)
          : first
          ? -1
          : 1;
    });
  }
  // With test isolation, workers can share a file. They take its tests one by
  // one, so what is left is split evenly between them.
  final slotsOf = <String, List<int>>{};
  for (final (slot, row) in slots) {
    if (state.running[row.id] case final test? when !test.recheck) {
      (slotsOf[test.file] ??= []).add(slot);
    }
  }
  ({int done, int left}) workOf(int slot, String file) {
    final done = state.fileDone[file] ?? 0;
    final left = max(0, (state.fileTotals[file] ?? 0) - done);
    final sharing = slotsOf[file]!;
    if (sharing.length == 1) {
      return (done: done, left: left);
    }
    final extra = sharing.indexOf(slot) < left % sharing.length ? 1 : 0;
    return (done: state.slotDone[(slot: slot, file: file)] ?? 0, left: left ~/ sharing.length + extra);
  }

  String label(int slot) => 'w${(slot + 1).toString().padLeft(2, '0')}';
  for (final (slot, row) in slots.take(limit)) {
    final test = state.running[row.id];
    final file = test?.file;
    final (:done, left: assigned) = test == null || test.recheck ? (done: 0, left: 0) : workOf(slot, test.file);
    final size = done + assigned;
    final usage = sample?.workers[row.id];
    final took = test == null ? null : now.difference(test.since);
    final slow = took != null && _isSlow(took);
    final name = file == null ? row.status : file.split(_pathSeparator).last;
    final short = name.length > '_test.dart'.length && name.endsWith('_test.dart')
        ? name.substring(0, name.length - '_test.dart'.length)
        : name;
    // The note goes first where the column is too narrow.
    final (shown, note) = [
      if (slow) ...[(name, _slowNote), (short, _slowNote)],
      (name, ''),
    ].firstWhere((it) => visibleLength(it.$1) + it.$2.length <= fileWidth, orElse: () => (short, ''));
    final display = note.isEmpty ? shown : '$shown$_dim$note';
    final bar = test == null || test.recheck ? ' ' * barWidth : progressBar(done, size, barWidth, failed: false);
    final fraction = test == null
        ? ''
        : test.recheck
        ? 'recheck'
        : '$done/$size';
    final color = slow
        ? _yellow
        : test == null
        ? _dim
        : '';
    final rail = timeline == null ? '' : ' ${timeline.render(slot, laneWidth)}';
    final rate = timeline == null ? '' : ' ${timeline.rate(slot).toString().padLeft(4)}';
    lines.add(
      '$_dim${label(slot).padLeft(4)}$_reset$rail $color${field(display, fileWidth)}$_reset $bar'
      '${fractionVisible ? ' ${fraction.padLeft(9)}' : ''} ${assigned.toString().padLeft(5)}$rate ${(usage == null ? '—' : cpu(usage.cpuCores)).padLeft(cpuWidth)} '
      '${(usage == null ? '—' : formatRamGb(usage.rssBytes)).padLeft(5)}'
      '${age ? ' $color${(took == null ? '—' : formatDuration(took)).padLeft(6)}$_reset' : ''}',
    );
  }
  if (overflow) lines.add('$_dim   and ${slots.length - limit} more$_reset');
  final active = slots.where((slot) => state.running.containsKey(slot.$2.id)).toList()
    ..sort((a, b) => state.running[a.$2.id]!.since.compareTo(state.running[b.$2.id]!.since));
  for (final (index, (slot, row)) in active.take(min(2, height - lines.length)).indexed) {
    final test = state.running[row.id]!;
    final took = now.difference(test.since);
    final slow = _isSlow(took);
    if (!slow && !test.recheck && index > 0) break;
    final prefix = ' $_dim› ${label(slot)}$_reset  ${slow ? _yellow : ''}${formatDuration(took)}  ';
    final note = slow ? '$_yellow$_dim$_slowNote' : '';
    final room = max(1, width - visibleLength(prefix) - visibleLength(note));
    lines.add('$prefix${truncate(test.name.replaceAll(_lineBreaks, ' '), room)}$note$_reset');
  }
  return lines.map((line) => truncate(line.replaceAll(_lineBreaks, ' '), width)).toList();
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
  return '$color${'━' * filled}$_reset$_dim${'─' * rest}$_reset';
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

/// How many columns [text] takes in a terminal, without ANSI escapes.
int visibleLength(String text) {
  var cells = 0;
  final counter = _CellCounter();
  for (final rune in text.replaceAll(_escape, '').runes) {
    cells += counter.next(rune);
  }
  return cells;
}

/// How many rows [line] takes in a terminal with [columns]. One when those are
/// unknown, zero or less: a row too many would erase what is above.
int terminalRows(String line, int columns) {
  if (columns <= 0) {
    return 1;
  }
  int rows = 1;
  int column = 0;
  final counter = _CellCounter();
  for (final rune in line.runes) {
    final cells = counter.next(rune);
    if (rune == 0x09) {
      // The next tab stop, a tab never starts a new row.
      column = min(columns - 1, (column ~/ 8 + 1) * 8);
      continue;
    }
    if (column > 0 && column + cells > columns) {
      rows++;
      column = 0;
    }
    column += cells;
  }
  return rows;
}

/// How many columns each character takes after the ones before it.
class _CellCounter {
  int? _previous;
  int _previousCells = 0;

  int next(int rune) {
    final int cells;
    if (_previous == 0x200D) {
      // Joined to the one before, as in family emojis.
      cells = 0;
    } else if (rune == 0xFE0F) {
      // Turns a narrow symbol into a wide emoji.
      cells = _previousCells == 1 ? 1 : 0;
    } else {
      cells = _cellsOf(rune);
    }
    _previous = rune;
    return _previousCells = cells;
  }
}

/// How many columns [rune] takes: none when it only changes the one before,
/// two for East Asian characters and emojis. Only roughly, the marks of some
/// scripts like Hebrew count as one.
int _cellsOf(int rune) => switch (rune) {
  < 0x20 || >= 0x7F && < 0xA0 => 0,
  // Combining marks, joiners, variation selectors and skin tones.
  >= 0x300 && <= 0x36F || >= 0x200B && <= 0x200F || >= 0x20D0 && <= 0x20FF => 0,
  >= 0xFE00 && <= 0xFE0F || >= 0x1F3FB && <= 0x1F3FF => 0,
  >= 0x1100 && <= 0x115F || >= 0x2E80 && <= 0xA4CF || >= 0xAC00 && <= 0xD7A3 => 2,
  >= 0xF900 && <= 0xFAFF || >= 0xFE30 && <= 0xFE6F || >= 0xFF00 && <= 0xFF60 || >= 0xFFE0 && <= 0xFFE6 => 2,
  >= 0x1F300 && <= 0x1FAFF || >= 0x20000 && <= 0x3FFFD => 2,
  // Tangut, Khitan, Nushu and the old Japanese syllables.
  >= 0x16FE0 && <= 0x18D08 || >= 0x1AFF0 && <= 0x1B2FB => 2,
  0x1F004 || 0x1F0CF || 0x1F18E || >= 0x1F191 && <= 0x1F19A || >= 0x1F200 && <= 0x1F265 => 2,
  // The symbols among narrow ones that are emojis on their own.
  >= 0x231A && <= 0x231B || >= 0x2329 && <= 0x232A || >= 0x23E9 && <= 0x23EC || 0x23F0 || 0x23F3 => 2,
  >= 0x25FD && <= 0x25FE || >= 0x2614 && <= 0x2615 || >= 0x2648 && <= 0x2653 || 0x267F || 0x2693 => 2,
  0x26A1 || >= 0x26AA && <= 0x26AB || >= 0x26BD && <= 0x26BE || >= 0x26C4 && <= 0x26C5 || 0x26CE || 0x26D4 => 2,
  0x26EA || >= 0x26F2 && <= 0x26F3 || 0x26F5 || 0x26FA || 0x26FD || 0x2705 || >= 0x270A && <= 0x270B => 2,
  0x2728 || 0x274C || 0x274E || >= 0x2753 && <= 0x2755 || 0x2757 || >= 0x2795 && <= 0x2797 || 0x27B0 => 2,
  0x27BF || >= 0x2B1B && <= 0x2B1C || 0x2B50 || 0x2B55 => 2,
  _ => 1,
};

/// [text] cut to [width] columns with an ellipsis, escapes kept.
String truncate(String text, int width) {
  if (visibleLength(text) <= width) {
    return text;
  }
  final buffer = StringBuffer();
  var visible = 0;
  final counter = _CellCounter();
  for (final match in _escapeOrCharacter.allMatches(text)) {
    final token = match[0]!;
    if (token.startsWith('\x1B')) {
      buffer.write(token);
      continue;
    }
    final cells = counter.next(token.runes.first);
    if (visible + cells > width - 1) {
      break;
    }
    buffer.write(token);
    visible += cells;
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
