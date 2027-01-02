# Changelog

## Unreleased

- With `--isolation=test`, a file with a `tearDownAll`, or an `addTearDown` inside a `setUpAll`, runs on one worker again. Two workers could start its server or database at the same time. A file with other `setUpAll`s runs in parallel once each of them ran.
- Add `// hottest: parallel` at the top of a test file whose tests and setup can run on several workers at once.
  The default `--isolation=file` then splits it into up to 32 parts, each with its own `setUpAll` and `tearDownAll`.
  `--isolation=test` shares it between workers even with a `tearDownAll`.
  hottest suggests the comment when a file holds up the run ([#60](https://github.com/passsy/hottest/issues/60)).
- Several hottest can run in one project at the same time. Two that started together could run each other's tests, and one said `✓ 0 passed`. `build/hottest/failures/` now keeps the failure logs of tests that did not run, instead of being emptied by each run.
- `--watch` exits with an error when another one already watches some of the same test files or folders.
- Fixed a killed run whose compiler finished later replacing the newer kernel of the next run.
- Fixed `--watch` running tests with the `--dart-define`s of the last watch, or the `FlutterVersion` from before a Flutter upgrade.
- `setUpAll` and `tearDownAll` now have their own timings, timeouts and failure reports ([#115](https://github.com/passsy/hottest/pull/115)).
  With the default `--isolation=file`, a failed setup blocks the group's remaining tests and is not tried again.
  A failed cleanup leaves completed results intact.
  Thanks to @akzarma for [#98](https://github.com/passsy/hottest/pull/98).
- On Linux, `--watch` notices saves again in a directory that was deleted and created again, for example by switching branches ([#87](https://github.com/passsy/hottest/issues/87)).
- `--watch` no longer quits when an asset is missing at a restart.
  It shows the error and goes on once the asset is back.
- CPU and memory figures now include programs your tests start, such as `dart`, `git`, and `sh`.
- Fixed `--skip-unchanged` missing file changes or test failures when paths use symlinks or different capitalization ([#94](https://github.com/passsy/hottest/issues/94)).
- With `--isolation=file`, hottest prints `Result:` before rerunning failed tests alone. The short log and live view also show how each rerun ended.
- `--skip-unchanged` no longer skips a test file after a test in it crashed once in a plain `--isolation=test` run ([#95](https://github.com/passsy/hottest/issues/95)).
- Redirected output outside CI now shows a short log with links to failure files. Use `--live=log` for the previous long log.
- Fixed tests running with an old asset bundle after adding the first variant of an image to an existing `2.0x` folder ([#93](https://github.com/passsy/hottest/issues/93)).
  `--watch` notices it too.
- The warning about slow test files shows the full path of files with a space in their path and no longer adds up different files ([#96](https://github.com/passsy/hottest/issues/96)).
- Fixed `--tags` and `--exclude-tags` being ignored in Dart projects ([#92](https://github.com/passsy/hottest/issues/92)).
- Fixed `@Tags`, `@Skip`, `@Timeout` and `@TestOn` being ignored on test files that import `package:test` or `package:flutter_test` with a prefix, like `@t.Tags(['slow'])` ([#109](https://github.com/passsy/hottest/issues/109)).
- Fixed `@Skip` reasons with an unmatched parenthesis or in triple quotes being ignored or stopping the run.
- An invalid `--tags` or `--exclude-tags` selector prints a usage error and exits with 64 before compiling, instead of crashing the workers ([#108](https://github.com/passsy/hottest/issues/108)).
- Fixed hottest exiting 0 when `--tags` and `--exclude-tags` leave no test to run ([#107](https://github.com/passsy/hottest/issues/107)).
  It exits 79, like `dart test` and `flutter test`.
- `--isolation=test` runs `main()` of a test file once per test instead of twice with `--tags`, `--exclude-tags`, `@TestOn`, or `test_on` or `tags` in `dart_test.yaml` ([#110](https://github.com/passsy/hottest/issues/110)).
  This also fixes Flutter tests that failed there because `main()` tried to create its own binding twice.

## 0.4.0

- Fixed hottest using only 1–2 workers on busy Macs with plenty of RAM ([#62](https://github.com/passsy/hottest/issues/62)).
  macOS counts inactive memory as available while the kernel reports normal memory pressure, and shrinks the pool on warn and critical pressure instead.
- The memory guard reserves at most 2 GiB for the OS instead of 10% of RAM, no longer caps all workers at 55% of RAM, and sizes new workers by the median worker instead of the largest.
- Added `--no-memory-guard` (or `HOTTEST_MEMORY_GUARD=off`) to run as many workers as requested regardless of free RAM.
  Flutter workers then restart only every 200 engines.
- `resources.json` reports available memory, memory pressure, and memory inside a memory-limited Linux container.

[diff v0.3.0...v0.4.0](https://github.com/passsy/hottest/compare/v0.3.0...v0.4.0)

## 0.3.0

- **Breaking** Every test file runs in its own fresh lightweight Flutter engine or Dart isolate inside warm workers by default (`--isolation=file`), resetting `Directory.current` between files. Slow files are no longer split automatically; hottest warns when a single file dominates a run instead.
  Pass `--isolation=test` to run every test in its own fresh engine or isolate in parallel and catch hidden order dependencies.
  Replaces `--isolate-files`, `--fresh-worker-per-test`, and `--check-static-state` from 0.2.0.
- Added `--isolate-fonts` to recycle Flutter workers that loaded custom fonts (`FontLoader` / `loadFontFromList`) at the active isolation boundary ([#39](https://github.com/passsy/hottest/issues/39)).
- Adaptive worker scaling and memory guard: starts at 3/4 of available cores (2 on 2-core machines, respecting Linux cgroup CPU and memory limits), adds workers when CPU has room, soft-parks warm workers when CPU saturates, retires idle workers once all files are claimed, and scales down (to 1 worker if needed) to stay within the memory other processes leave over (counting compressed memory on macOS and private commit on Windows). Recycles Flutter workers that outgrow their memory share without thrash-recycling fresh workers below their first-engine baseline.
- Runs Windows package-kernel filling detached at below-normal priority after hottest exits, matching macOS and Linux.
- Interactive terminals now show a live worker table with per-file progress, CPU/RAM usage, and a rolling 250 ms test timeline by default (`--live=timeline`; `--live=workers` hides the timeline).
- On CI and redirected output (or with `--live=log` in a terminal), prints a structured log instead of dots: startup step durations, per-second progress counts with workers, time left, CPU, memory and free RAM, failures with errors as they happen, worker scaling steps with reasons, and slow-test lines after 20 s (then every 10 s).
- Added `--timeline` (`--timeline-path`) to write an offline interactive HTML worker timeline (`build/hottest/timeline.html`) with test spans, scheduling decisions, and CPU/RAM charts.
- Fixed `--coverage` crashing with `Service connection disposed` on exited workers ([#8](https://github.com/passsy/hottest/issues/8), [#30](https://github.com/passsy/hottest/issues/30)).
- `--coverage` now honors `// coverage:ignore-file`, `// coverage:ignore-line`, and `// coverage:ignore-start` / `ignore-end` using Flutter's `package:coverage` parser ([#37](https://github.com/passsy/hottest/issues/37)), preserves coverage from workers that hang, crash, or exit while parked, and stops failed retries from masking hits of later passing retries in the same file.
- Runs test files outside `test/`, like `hottest e2e` or `hottest tool/a_test.dart`, using the closest `flutter_test_config.dart`, including in `--watch`.
- Test files with custom bindings share the main worker pool by declaring alone in a fresh engine or isolate.
- A Flutter test that fails after earlier tests in its file and passes alone lists the exact Flutter settings that differed at its start (sizes, pixel ratios, locale, text scale, brightness, platform override, `timeDilation`).
- Runs group `tearDownAll` when leaving a group before the next sibling group, and reports a `tearDownAll` that crashes its worker without losing its file's test results.
- Workers receive their initial file list over stdin, fixing `Argument list too long` on Linux for large suites.
- Runs native build hooks before bundling assets ([#18](https://github.com/passsy/hottest/issues/18)) and fixes native build hooks failing on Windows.
- Fixed `--watch` hanging after a compile error, missing edits in subdirectories on Linux, and ending compiles missing a pub package with "Run pub get".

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
