# Benchmarks

Every number hottest publishes comes from these scripts, and anyone can run them again.

```bash
dart benchmark/prepare.dart --flutter-root=<flutter sdk>
dart benchmark/run.dart --flutter-root=<flutter sdk> [--fixtures=go_router,bloc] \
  [--scenarios=warm,edit,cold,watch,cached|none] [--runs=5] [--concurrency=8|default] [--ci]
```

`prepare.dart` clones each fixture of [fixtures.json](fixtures.json) at its pinned commit into `benchmark/.fixtures` and runs `pub get` with the fixture's SDK.
A fixture with `"flutter": "<tag or commit>"` runs on the Flutter version its project pins, in its `.fvmrc`, a `.flutter` submodule, `pubspec.yaml` or the CI workflow that runs its tests; [puro2](https://puro2.phntm.xyz) installs it once into `~/.puro/envs`.
The others run on `--flutter-root`.
`"args"` are passed to both runners, like the `--exclude-tags` of the project's CI, `"submodules": true` checks out the submodules, `"setup"` lists the shell commands the project's CI runs before its tests, like a stub for a gitignored file, and `"build_runner": true` generates the files that are not checked in.
`"requires": {"<os>": {"<path>": "<how to install it>"}}` names a file the tests load on that OS, like lotti's libmpv on macOS; `run.dart` stops before the first run while one is missing.
`--scenarios=none` only runs the reference runs, to check that both runners run the same tests green on a machine before timing them.
The `flutter` fixture is the framework's own suite, `packages/flutter/test` of the SDK, at the SDK's commit.
`run.dart` writes `benchmark/results/<time>/results.json` with every sample, the machine, the SDK version and the hottest commit, and the full output of every run to `logs/`.

## Three numbers

hottest publishes three comparisons, each for its own question.

| | Command | Question |
| --- | --- | --- |
| **Developer machine** | `--concurrency=default` | How long does a human or an agent wait for `flutter test` against `hottest`, as both come? |
| **CI server** | `--ci --concurrency=default --scenarios=cold,cached` | How long does a CI job take? |
| **Same parallelism** | `--concurrency=8` | Which runner is faster with the same processes? hottest compares its own changes with this one. |

- **Default parallelism.** Without a flag `flutter test` and `dart test` run half the logical CPUs at once.
  hottest starts 3 workers per 4 CPUs it may use, also in a container that limits them, and 4 under `--watch`.
  The results record the default of `flutter test` and the workers of every hottest run.
- **Same parallelism.** `flutter test --concurrency=N` and `dart test --concurrency=N` run against `hottest --workers=N`.
  Anyone can pick another N, a smaller one makes `flutter test` look better on a big machine.
- **CI.** `--ci` sets `CI=true` for both runners, which CI servers set.
  hottest then fills a cache it found from an earlier job before it ends, inside the time, instead of in the background, and fills none without one.
  Most CI jobs keep no cache, `cold` measures that; `cached` shows what each runner gains from one.
  [benchmark.yml](../.github/workflows/benchmark.yml) runs it on GitHub Actions or Blacksmith runners, one job per fixture and runner.

### Top pub.dev packages

[top_packages.json](top_packages.json) holds the 100 most liked packages on pub.dev that have tests this setup can run, 86 of them, at the commit measured on 2026-11-27.
Packages of one repository share a checkout.
The same scripts run them, under the same rules:

```bash
dart benchmark/prepare.dart --flutter-root=<flutter sdk> --fixtures-file=top_packages.json
dart benchmark/run.dart --flutter-root=<flutter sdk> --fixtures-file=top_packages.json --scenarios=warm,cold --runs=3
```

Left out are the packages that live in the Dart SDK repository (vm_service, analyzer, meta, frontend_server_client, dds, dds_service_extensions), the ones without tests (web, json_annotation, lints, flutter_lints, node_preamble), and win32, jni and devtools_shared, whose tests need setup a Mac lacks.
Some tests need more on the machine: the `test` package Node and Chrome, `sse` and `webdriver` chromedriver.
Without them those tests fail, and the package has no valid sample on that machine.

## Rules

- **Same SDK.** Both runners use the fixture's Flutter SDK, also for `pub get`: the version the project pins, or the one given with `--flutter-root`.
- **Same parallelism, or each its default.** See [Three numbers](#three-numbers), `--concurrency=8` when not given.
- **Patched tests, the same for both.** hottest runs every test in a fresh isolate or engine, so a test that passes only after the tests before it fails there.
  `prepare.dart` applies `patches/<fixture>.patch` after the checkout, which fixes such tests, and both runners run the patched suite.
  See [Patches](#patches).
- **Same tests, same result.** A first run of each runner is discarded.
  Both write a JSON report of it, and the outcome of every test must be the same in both, by file and name.
  Otherwise every sample of the fixture is invalid, and the results list the tests that differ.
  The reference run of `flutter test` records its passed, skipped and failed counts.
- **Only green runs count.** A sample with a failed test, an exit code other than 0, or other counts than the reference is marked invalid in the results.
  A fixture that fails a test on a machine has no valid sample there.
  A flaky test of hottest passed in a fresh worker, so it counts as passed, and the sample records it as flaky.
- **Same network.** hottest blocks the network by default, `flutter test` does not, so hottest runs with `--allow-network`.
  Without it, Flutter's golden comparator would skip its comparisons under hottest.
- **Skia Gold from a local cache.** For the `flutter` fixture, [gold_cache.dart](gold_cache.dart) answers the requests of Flutter's golden comparator, for both runners alike.
  See [Skia Gold](#skia-gold).
- **Interleaved.** Each round runs both runners, the order flips every round, so thermal and cache drift hits both alike.
- **Nothing in the background.** Before each run the script waits until no `flutter_tester`, `frontend_server`, `flutter_tools` or hottest process is left, also the package kernels hottest compiles after it exited.
- **An awake machine.** On macOS the benchmark keeps the Mac awake with `caffeinate`. A Mac with its lid closed sleeps anyway and runs only in short wakes, so after every sample the benchmark reads the power log, `pmset -g log`. A sample during which the Mac slept runs again, up to three times, and the results keep it under `slept_trials`.
- **A fresh hottest cache.** `XDG_CACHE_HOME` points into the results folder, so `~/.cache/hottest` of the machine is never read.
- **Medians**, with min, max and every sample in the results.

## Patches

A test that passes only because an earlier test of its file left something behind, like an initialized cache, a test binding or locale data, fails when it runs alone.
`flutter test` runs a file's tests in one isolate, hottest each test in its own, see [the README](../README.md#a-test-passes-with-flutter-test-but-fails-with-hottest).
Adopting hottest means fixing such tests, so the benchmark fixes them too: [patches/](patches) holds one patch per fixture, made with `git diff -- test`, which changes only test code and makes each test set up what it needs.
Both runners then pass every test.

## Scenarios

| Scenario | Before each run | What it shows |
| --- | --- | --- |
| `warm` | nothing changed since the last run | rerunning the suite, as before a commit |
| `edit` | a new function appended to a library file of the package | the edit-and-test loop |
| `cold` | `build/`, `.dart_tool/flutter_build`, `.dart_tool/test` (the kernel of `dart test`) and hottest's compile caches deleted, not the executable `bin/hottest` compiles of itself | a first run on a fresh CI machine without a cache |
| `cached` | every cache kept, every other file of the checkout given a new modification time | a CI job that restores the caches of both runners into a fresh clone |
| `watch` | the same edit, then `flutter test <file>`, against a running `hottest --watch <file>` measured from the save to the result | the loop while working on one test |

`flutter test` has no watch mode, so `watch` compares against what a developer runs instead.

## Skia Gold

Flutter's `flutter_test_config.dart` asks Skia Gold once per test file whether it is reachable, and once per golden test for the expected image.
Gold answers a machine about 7 requests a second, so without a cache the `flutter` fixture measures Gold's rate limit and not the runners.

For a fixture with `"gold_cache": true`, `run.dart` starts a local server on the loopback and changes one line of the SDK's `packages/flutter_goldens/lib/flutter_goldens.dart` for the time of the benchmark.
The golden comparator's `HttpClient` then connects to that server, whose port it reads from `HOTTEST_BENCHMARK_GOLD_PORT`.
The file is restored when the fixture is done, also on Ctrl-C.
After a crash, `git -C <flutter sdk> checkout packages/flutter_goldens` restores it, and `run.dart` refuses to start until then.

The server answers a request it has seen from `benchmark/.fixtures/gold_cache`, and sends one it has not seen to Gold once, keeping the answer.
The discarded reference runs fill the cache, so the timed runs find every answer there.
Every sample records `gold_cache_misses`, the requests that still went to Gold, and a sample with any is marked invalid.
The fixture records all hits and misses.
On a machine without the cache, the first reference run takes longer while it fills it, about 13 seconds on an Apple M5 Max with 630 answers.

## Known limits

- hottest runs every file in a fresh engine of its own inside a warm worker, `flutter test` in a process of its own.
- `cold` is slower with hottest: it compiles one entrypoint with every test file and caches the package kernels, which pays off from the second run on.
- hottest declares every file more often than `flutter test`: once in the worker to learn its tests, and again in the engine that runs them.
  A file that installs another binding than the default one declares a third time, alone in a fresh engine.
  With the Gold cache that costs a request on the loopback, against Gold itself it would cost time.
