import 'dart:io';

/// The text of `hottest --help`.
///
/// Edit the texts below as they read. Each line of a text stays a line, and
/// lines longer than [_width] wrap. Lines that start with a space are code and
/// never wrap. Each option prints in bold, its description below it.
String usage({bool? bold}) {
  final useBold = bold ?? (stdout.hasTerminal && stdout.supportsAnsiEscapes);
  final out = StringBuffer()
    ..writeln(_wrap(_intro, ''))
    ..writeln();
  for (final (title, options) in _sections) {
    out.writeln(title);
    for (final (:flags, :description) in options) {
      out
        ..writeln(useBold ? '  \x1B[1m$flags\x1B[0m' : '  $flags')
        ..writeln(_wrap(description, '    '));
    }
    out.writeln();
  }
  out.writeln(_wrap(_outro, ''));
  return '$out';
}

const _width = 80;

String _wrap(String text, String indent) {
  final lines = <String>[];
  for (final line in text.trim().split('\n')) {
    if (line.trim().isEmpty || line.startsWith(' ')) {
      lines.add(line.trim().isEmpty ? '' : '$indent${line.trimRight()}');
      continue;
    }
    String current = '';
    for (final word in line.trim().split(RegExp(' +'))) {
      if (current.isNotEmpty && indent.length + current.length + 1 + word.length > _width) {
        lines.add('$indent$current');
        current = '';
      }
      current = current.isEmpty ? word : '$current $word';
    }
    lines.add('$indent$current');
  }
  return lines.join('\n');
}

typedef _Option = ({String flags, String description});

const _intro = '''
Executes tests of a Dart or Flutter project as efficiently as possible.

Usage: hottest [options] [paths...]

Without paths, it runs all tests in test/. Paths may name test files or folders anywhere in the project, like e2e/.

"hottest" runs tests in two modes. "--isolation=file" (default) runs the tests of a file one after another, exactly like "dart test" / "flutter test", with shared memory in the same isolate.
"hottest --isolation=test" runs each test in its own isolate. This prevents accidental shared memory between tests and allows the workers to run all tests in parallel.
Neither mode is "better". Try both and use whichever makes the tests in your project run faster.
''';

const List<(String, List<_Option>)> _sections = [
  (
    'Run',
    [
      (
        flags: '--isolation=<file|test>',
        description: '''
file: executes files in parallel, but the tests within a file sequentially. All tests of a file share a fresh isolate or engine, like "flutter test" (default). Files with the comment // hottest: parallel are split into parts.
test: every test is executed in a fresh isolate or engine. Best parallelization due to full isolation.
Limitation of test: files with a tearDownAll are expected to share a resource and will not be split across multiple workers, unless they have the comment // hottest: parallel.

Neither mode is better than the other. Try both and see what runs faster for your code base.
--isolation=file can be faster for thousands of tests that complete in 1-2ms, files with a slow setUpAll, or widget tests loading fonts.
--isolation=test is usually faster when many slow tests (e.g. widget tests) share a single test file.

''',
      ),
      (
        flags: '--isolate-fonts',
        description: '''
Recycle Flutter workers that loaded custom fonts (FontLoader / loadFontFromList) before the next file (--isolation=file) or test (--isolation=test). Off by default for speed. This is slow because it can require a new worker process. But it exposes tests that depend on fonts loaded by earlier tests. See https://github.com/passsy/hottest/issues/39
''',
      ),
      (
        flags: '-j, --workers=<n>',
        description: '''
Maximum workers. Low memory can reduce this.
Default starts at 3 per 4 cores and adapts. Watch mode aims for 80% of the CPU.
Also --concurrency, like flutter test.
''',
      ),
      (
        flags: '--no-memory-guard',
        description: '''
Disable RAM limits on worker count and size-based recycling (keeps the 200-engine cap; or set HOTTEST_MEMORY_GUARD=off).
''',
      ),
      (
        flags: '--allow-network',
        description: '''
Let tests reach the network, which they can't by default. Widget tests keep Flutter's mock.
''',
      ),
      (flags: '--dart-define=<KEY=value>', description: 'Like flutter test, repeatable.'),
      (flags: '--dart-flags=<flags>', description: 'Flags for the Dart VM of the workers.'),
      (flags: '--force-compile', description: 'Compile even when no source changed.'),
      (
        flags: '--watch',
        description: '''
Keep running: hot reload saved files and rerun.
In a pipe or file, each run ends with a line that says done.
''',
      ),
      (
        flags: '--skip-unchanged',
        description: '''
Leave out test files whose selected tests all passed or were skipped in an earlier run and whose inputs have not changed since. Failed and flaky tests always run again.

hottest checks the size and modification time of the test file and its local Dart sources, including path dependencies. It checks the package configuration and lockfile and assumes packages in the pub cache are unchanged. It hashes ordinary file reads in the project and its path dependencies. Directory listings there prevent skipping the test file.
A file whose test calls spawnUri or spawnHybrid always runs, and so does a file with the comment // hottest: no-skip-unchanged.
Not tracked, so add the comment to tests that depend on them:
- external programs (like Python) and what they read
- reads outside the project and its path dependencies, like /tmp or ~/
- reads of native code, plugins and platform channels
- environment variables, time and network
Not with --coverage, --total-shards or --test-randomize-ordering-seed.
''',
      ),
    ],
  ),
  (
    'Select tests',
    [
      (flags: '-n, --name=<text>', description: 'Only tests whose name contains the text.'),
      (flags: '--exclude=<file>[,<file>]', description: 'Leave out these test files.'),
      (flags: '-t, --tags=<selector>', description: 'Only tests whose tags match, repeatable. Also --tag.'),
      (
        flags: '-x, --exclude-tags=<selector>',
        description: 'Leave out tests whose tags match, repeatable. Also --exclude-tag.',
      ),
      (
        flags: '--total-shards=<n> --shard-index=<i>',
        description: 'Split the tests into n shards and run shard i, from 0.',
      ),
      (flags: '--test-randomize-ordering-seed=<n|random>', description: 'Shuffle the tests with this seed.'),
    ],
  ),
  (
    'Report',
    [
      (flags: '--verbose', description: 'Print where the time went.'),
      (flags: '--coverage', description: 'Write coverage/lcov.info.'),
      (flags: '--coverage-path=<path>', description: 'Write the coverage there instead.'),
      (
        flags: '--live=<timeline|workers|log>',
        description: '''
Show worker progress with their latest tests (timeline, default) or without (workers) in interactive terminals. log prints the long log of CI, with a line per second, full errors, scaling and slow tests.
With --watch, or in a pipe or file, a short log links to the full errors.
''',
      ),
      (
        flags: '--timeline',
        description: '''
Write build/hottest/timeline.html with test spans, worker CPU and memory. Refreshes on watch runs.
''',
      ),
      (flags: '--timeline-path=<path>', description: 'Write the timeline there instead.'),
      (flags: '--file-reporter=<json|junit>:<path>', description: 'Also write the results to a file, repeatable.'),
    ],
  ),
  (
    'Comments at the top of a test file',
    [
      (
        flags: '// hottest: parallel',
        description: '''
The tests of this file and their setup can run on several workers at once.
--isolation=file: splits the file into up to 32 parts. Each part runs like a file of its own, with its own setUpAll and tearDownAll. Worth it for a file with many independent tests that holds up the run.
--isolation=test: shares the file between workers even with a tearDownAll.
''',
      ),
      (
        flags: '// hottest: no-skip-unchanged',
        description: 'Run this file also when --skip-unchanged would leave it out.',
      ),
    ],
  ),
  (
    'SDK, by default the one pub get ran with',
    [
      (flags: '--flutter-sdk=<folder>, --dart-sdk=<folder>', description: 'The folder of the SDK.'),
      (flags: '--flutter-binary=<path>, --dart-binary=<path>', description: 'The flutter or dart executable.'),
      (
        flags: '--flutter-command=<command>, --dart-command=<command>',
        description: 'A command that runs the SDK, like "puro flutter".',
      ),
    ],
  ),
  (
    'Help',
    [
      (flags: '-h, --help', description: 'Print this.'),
      (flags: '--version', description: 'Print the version of hottest.'),
    ],
  ),
  (
    'Commands',
    [
      (flags: 'hottest upgrade [version]', description: 'Install the latest release, or that one.'),
      (flags: 'hottest cache [clean | max-size [size]]', description: 'Show, delete or limit the kernel cache.'),
    ],
  ),
];

const _outro = '''
Options take their value as --name=<value> or --name <value>. A flag is turned off with --no-<flag>, and -- ends the options.

Once a day, hottest looks for a new release and says so after a run, not on CI and not with HOTTEST_NO_UPDATE_CHECK set.

Each failure is printed the moment it happens, with a log file that has its errors and output. For fast feedback, read the output while the tests run and start on the first failure, long before the slowest test ends.

While you work on the code, or to run only some tests, use
  hottest --skip-unchanged --isolation=test [paths...]
It leaves out what still passes, runs the tests of a file in parallel and does not run failed tests a second time. When you are done, run
  hottest --skip-unchanged
once, which runs the tests of a file in order, like flutter test and CI.
''';
