# Changelog

## Unreleased

- **Breaking** Every test runs in a fresh isolate or engine of its own by default (`--isolation=test`), so a test passes or fails the same, whichever tests ran before it and whichever worker runs it.
  `--isolation=file` runs the tests of a file one after another in one isolate or engine, like `flutter test`.
  That is faster for thousands of tests that take a millisecond, but a test can see state the tests before it left behind.
  It replaces `--isolate-files` and `--fresh-worker-per-test` of 0.2.0, which started a fresh worker process per file or per test.
- Runs the build hooks before it bundles the assets, not at the same time ([#18](https://github.com/passsy/hottest/issues/18)).
  `flutter test` runs the hooks again for the bundle, so a hook that writes into its package directory, like `liquid_glass_renderer`'s shader bundle, failed when both wrote the same file.
  The bundle still builds while the tests compile.
- `--watch` compiles again once a compile error is fixed. It stopped reacting to saves, and `q` no longer quit.
- `--watch` ends a compile that fails on a package pub get has not added yet with "Run pub get".
- A tearDownAll that crashes its worker (`exit()`, a native crash) is reported at the end of the run, with the worker's output.
  The tests of its file keep their results, and the test of the next file no longer fails or turns flaky for it.
- **Breaking** `--check-static-state` is gone.
  Every test file runs in an engine or isolate of its own, so no state leaks from one file into the next.
  The tests of a file no longer share state either, see `--isolation`.
- A test file that installs another test binding, or whose main only throws after other files declared, shares the warm workers with the other files.
  It declares alone in a fresh engine or isolate instead of in a worker process of its own, and no longer leaves `own_worker.json`, `other_binding.json` or `declares_binding.json` behind.
- A Flutter test that fails only without the tests before it, or only after them, says which of Flutter's settings differed at its start, like `view.devicePixelRatio: 3.0 alone, 1.0 after the tests before it`.
  It covers the sizes, paddings and pixel ratios of the views, a surface size, locale, text scale, brightness and the other platform values, the platform override and the time dilation.
  The advice for such a test no longer suggests `setUp`: each test creates what it needs and cleans it up with `addTearDown`.
- `--coverage` keeps the lines of tests that ran in a worker before it hung or crashed.
  They were missing from `lcov.info`, as the coverage of a worker was read only at its end.
- Runs test files outside `test/`, like `flutter test` does: `hottest e2e` or `hottest tool/a_test.dart`.
  It stopped with "is not in test/". Each file gets the `flutter_test_config.dart` closest to it, and reports name it by its path in the project.
  A path outside the project stops with "is not in the project".
  Timings and shared set-ups saved by an earlier version are learned again on the first run.

## 0.2.0

- Stops with "Run pub get" when `pubspec.yaml`, `pubspec_overrides.yaml` or `pubspec.lock` names a package that pub get has not added to the package config yet ([#11](https://github.com/passsy/hottest/issues/11)).
  The compile failed far from the cause, with `Couldn't resolve the package`.
  `--watch` says so when such a pubspec is saved, and restarts once pub get ran.
- A test file that replaces `goldenFileComparator` in its own `setUp` gets that comparator in its tests, as with `flutter test`.
  hottest restored the file's comparator after the file's `setUp`, so the file's one was never used ([#10](https://github.com/passsy/hottest/issues/10)).
- Says what it does until the first test runs: building, compiling, bundling assets, starting workers, analyzing the test files.
  A terminal shows it on one line that updates in place. A log gets a line for each step that takes longer than 2 seconds.
- All checkouts of a project share its compiled kernel: a new worktree, a fresh clone or a CI job starts from the one another checkout compiled.
  The compiler knows the project's own packages by their place in the repository, so their kernel holds no path of the checkout.
  On lichess a new worktree's first run compiles in 3.3 s instead of 7.0 s.
- The test timings are kept per project, so a run whose kernel misses, after a dependency bump or a Flutter upgrade, still starts the longest tests first.

## 0.1.0

- First release.
  Runs the tests of a Flutter or Dart project in warm workers, with the same outcome as `flutter test` and `dart test`.
- Compiles one entrypoint for all test files, incrementally, and caches the kernel and one kernel per package in `~/.cache/hottest`.
  On APFS the cached kernel and the one in `build/hottest` share their blocks instead of taking the disk space twice.
- Runs the tests that failed last time first, and the longest files first.
- `--watch` hot reloads saved files into the warm workers and reruns the selected tests.
- Replays a failed test in a fresh worker and reports tests that depend on state other tests left behind.
- Supports sharding, randomized order, JSON and JUnit reports, and coverage.
- Released as a native executable for macOS, Linux and Windows, installed by `install.sh` and `install.ps1`. `--version` prints the version.
- `hottest upgrade [version]` installs the latest release, or an earlier one.
  Once a day, hottest mentions a new release after a run, not on CI.
- `hottest cache` shows the kernel cache, `hottest cache clean` deletes it, `hottest cache max-size` limits it, 5 GB by default.
- Reads the test files with the analyzer the project has, in a process of its own, so hottest itself depends on no analyzer.
