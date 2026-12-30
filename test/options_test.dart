import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/cli/watch.dart';
import 'package:test/test.dart';

void main() {
  test('--skip-unchanged needs all tests for coverage, shards and a shuffled order', () {
    expect(() => Options.parse(['--skip-unchanged', '--coverage']), throwsA(isA<UsageException>()));
    expect(() => Options.parse(['--skip-unchanged', '--total-shards=2']), throwsA(isA<UsageException>()));
    for (final seed in ['1', 'random']) {
      expect(
        () => Options.parse(['--skip-unchanged', '--test-randomize-ordering-seed=$seed']),
        throwsA(isA<UsageException>()),
      );
    }
    expect(Options.parse(['--skip-unchanged', '--test-randomize-ordering-seed=0']).skipUnchanged, isTrue);
  });

  test('two CPUs start two workers in auto mode', () {
    expect([1, 2, 3, 4, 8, 18].map(initialWorkerCount), [1, 2, 2, 3, 6, 13]);
    expect(Options.parse(['--workers=1']).workers, 1);
    expect([1, 2, 4, 8, 18].map(initialWatchWorkerCount), [1, 2, 2, 4, 10]);
    expect(Options.parse(['--watch', '--workers=1']).workers, 1);
  });

  test('--watch says why it starts that many workers', () {
    String reason(List<String> arguments, int started, {double processors = 18}) =>
        workerCountReason(Options.parse(arguments), started: started, processors: processors);
    final planned = Options.parse(['--watch']).workers;
    expect(reason(['--watch'], planned), '18 cores, adapts to 80% CPU, -j sets a maximum');
    expect(reason(['--watch'], planned, processors: 2.5), '2.5 cores, adapts to 80% CPU, -j sets a maximum');
    expect(reason(['--watch'], planned, processors: 1), '1 core, -j sets a maximum');
    expect(reason(['--watch'], planned, processors: 0.5), '0.5 cores, -j sets a maximum');
    expect(reason(['--watch', '-j', '6'], 6), 'set by --workers');
    expect(reason(['--watch', '-j', '6'], 2), 'free memory allows no more, 6 otherwise');
  });

  test('live rails and the HTML timeline can be used independently or together', () {
    expect(Options.parse([]).liveTimeline, isTrue);
    expect(Options.parse(['--live=workers', '--timeline']).liveTimeline, isFalse);
    expect(Options.parse(['--live=timeline']).timelinePath, isNull);
    expect(Options.parse(['--live=workers']).liveTimeline, isFalse);
    final options = Options.parse(['--live', 'timeline', '--timeline', '--watch']);
    expect(options.liveTimeline, isTrue);
    expect(options.timelinePath, isNotNull);
    expect(Options.parse(['--live=log']).liveLog, isTrue);
    expect(Options.parse(['--live=log']).liveTimeline, isFalse);
    expect(Options.parse([]).liveLog, isFalse);
    expect(() => Options.parse(['--live=unknown']), throwsA(isA<UsageException>()));
  });

  test('timeline output is opt-in and accepts a custom path', () {
    expect(Options.parse([]).timelinePath, isNull);
    expect(Options.parse(['--timeline']).timelinePath, 'build/hottest/timeline.html');
    expect(Options.parse(['--timeline', '--no-timeline']).timelinePath, isNull);
    expect(Options.parse(['--timeline-path=report.html']).timelinePath, 'report.html');
  });

  test('--isolation is file by default, test on request, and rejects anything else', () {
    expect(Options.parse([]).isolation, Isolation.file);
    expect(Options.parse(['--isolation=file']).isolation, Isolation.file);
    expect(Options.parse(['--isolation=test']).isolation, Isolation.test);
    expect(() => Options.parse(['--isolation=none']), throwsA(isA<UsageException>()));
  });

  test('--isolate-fonts is off by default and can be toggled', () {
    expect(Options.parse([]).isolateFonts, isFalse);
    expect(Options.parse(['--isolate-fonts']).isolateFonts, isTrue);
    expect(Options.parse(['--isolate-fonts', '--no-isolate-fonts']).isolateFonts, isFalse);
  });

  test('--memory-guard is on by default, accepts on/off env values, and rejects typos', () {
    expect(Options.parse([], environment: const {}).memoryGuard, isTrue);
    expect(Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': ''}).memoryGuard, isTrue);
    expect(Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': '1'}).memoryGuard, isTrue);
    expect(Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': 'on'}).memoryGuard, isTrue);
    expect(Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': 'true'}).memoryGuard, isTrue);
    expect(Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': 'YES'}).memoryGuard, isTrue);
    expect(Options.parse(['--no-memory-guard'], environment: const {}).memoryGuard, isFalse);
    expect(Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': 'off'}).memoryGuard, isFalse);
    expect(Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': 'false'}).memoryGuard, isFalse);
    expect(Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': 'no'}).memoryGuard, isFalse);
    expect(Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': ' 0 '}).memoryGuard, isFalse);
    expect(Options.parse(['--memory-guard'], environment: const {'HOTTEST_MEMORY_GUARD': 'off'}).memoryGuard, isTrue);
    expect(() => Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': 'of'}), throwsA(isA<UsageException>()));
    expect(
      () => Options.parse([], environment: const {'HOTTEST_MEMORY_GUARD': 'disabled'}),
      throwsA(isA<UsageException>()),
    );
  });

  test('--tags and --exclude-tags accept selectors and reject invalid ones', () {
    final options = Options.parse(['--tags=slow && !network,ui', '-x', 'flaky || broken']);
    expect(options.tags, ['slow && !network', 'ui']);
    expect(options.excludeTags, ['flaky || broken']);

    Matcher rejects(String message) {
      return throwsA(isA<UsageException>().having((it) => it.message, 'message', contains(message)));
    }

    expect(() => Options.parse(['--tags=slow', '--tags=a &&']), rejects('--tags'));
    expect(() => Options.parse(['--exclude-tags=a &&']), rejects('--exclude-tags'));
    expect(() => Options.parse(['-t', 'a b']), rejects('"a b"'));
    expect(() => Options.parse(['--tags=']), rejects('""'));
  });
}
