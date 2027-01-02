<p align="center">
  <img src="doc/logo.png" alt="hottest logo" width="180">
</p>

<h1 align="center">hottest</h1>

<p align="center">
  <strong>A faster, hot-reloading test runner for Flutter and Dart.</strong>
</p>

<p align="center">
  <img src="doc/race.gif" alt="Animation: the same 62 tests on four cores, hottest on top, flutter test below. hottest analyzes and compiles once, boots four warm workers, runs the longest file first and steals tests, finishing 2.1× sooner. flutter test boots a process and compiles for every file and leaves cores idle behind one long file. A counter shows how many tests each runner has run. Every test cell has the same width in both runs." width="880">
  <br>
  <sub>Illustration, not a measurement: every test takes exactly as long in both runs.
  hottest wins on everything around them.</sub>
</p>

Most of the time spent waiting on `flutter test` has nothing to do with your assertions. The runner boots a fresh `flutter_tester` process for every file, recompiles packages that did not change, re-bundles unchanged assets, and runs files in discovery order so a late slow test file leaves cores idle at the end.

`hottest` is a drop-in replacement for `flutter test` and `dart test` that cuts out that overhead without touching your tests or `pubspec.yaml`. On lotti’s 49,761-test suite, a warm rerun on an M5 Max took **93.7 s with file isolation** and **188.7 s with test isolation**, compared with 1,550.1 s for `flutter test`.

```bash
# macOS & Linux
curl -fsSL https://raw.githubusercontent.com/passsy/hottest/main/install.sh | sh

# Windows (PowerShell)
irm https://raw.githubusercontent.com/passsy/hottest/main/install.ps1 | iex
```

```bash
cd my_flutter_app
hottest                             # run everything in test/
hottest --isolation=test            # isolate & parallelize individual tests
hottest --watch                     # hot-reload edits on every save
hottest --watch --name="checkout"   # fast loop on matching tests
```

By default, `hottest` runs tests file by file like `flutter test`. If your tests are truly isolated, try `hottest --isolation=test`—scheduling individual tests across workers can shave even more seconds off, especially on high-CPU machines ([details](#isolation-and-shared-state)). Pass `--timeline` to generate an interactive HTML [worker timeline](#worker-timeline) and diagnose bottlenecks or compare both modes.

> [!NOTE]
> `hottest` started as an experiment, but it is production-ready and built for real suites and CI today. The goal is to prove these ideas in practice so the Flutter and Dart teams can bring the best of them directly into `flutter test` and `dart test`.

---

## Real apps, real numbers

`hottest` runs each file in a fresh engine by default. With `--isolation=test`, every test gets a fresh engine. Tests in the same file can run in parallel unless the file [tears down a shared resource](#isolation-and-shared-state).
Both modes adjust worker counts automatically.

On an **M5 Max**, file isolation had the lower median after an edit on lotti and plezy. Test isolation had the lower median on zulip, mhabit and wger.
On **GitHub Actions** with a restored cache, file isolation had the lower median on all 4 apps.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="doc/benchmark-dark.png">
  <img alt="Compared with flutter test, hottest runs warm lotti on M5 Max 16.5× faster by default and 8.2× faster with isolated tests. Cached plezy on GitHub Actions runs 7.2× and 4.3× faster, respectively." src="doc/benchmark-light.png">
</picture>

<details>
<summary><strong>All times, speedups and methodology</strong></summary>

The [chart data](benchmark/highlights.csv) includes all 53 comparisons. M1 Max and Windows ranges span one cold, one warm and one after-edit run per configuration.

The lower hottest median in each row is **bold**. Speedups compare the median `flutter test` time with each hottest median using unrounded times. Small differences can fall within run-to-run variation.

### Apple M5 Max

**One line changed.** Add a function to the listed library, then rerun the whole suite.

| App | Edited file | `flutter test` | `hottest` file | `hottest` test |
| --- | --- | ---: | ---: | ---: |
| [lotti](https://github.com/matthiasn/lotti/tree/f2218ea93bae09d4c79080db3abd27542aedf8c9) | `lib/features/design_system/theme/design_tokens.dart` | 1,573.6 s | **97.9 s · 16.1×** | 209.8 s · 7.5× |
| [plezy](https://github.com/edde746/plezy/tree/b3d4e66da12e340c8653c777f85aef5bb777ad97) | `lib/services/settings_service.dart` | 136.5 s | **26.4 s · 5.2×** | 26.8 s · 5.1× |
| [zulip](https://github.com/zulip/zulip-flutter/tree/c0bbf7621cd2ecd56e042f1af72e968fc5d5b39f) | `lib/api/model/model.dart` | 29.8 s | 14.3 s · 2.1× | **12.7 s · 2.3×** |
| [mhabit](https://github.com/FriesI23/mhabit/tree/d54493c59eceae4aca8f9f585a41c2189c910aa9) | `lib/common/consts.dart` | 61.1 s | 22.9 s · 2.7× | **20.9 s · 2.9×** |
| [wger](https://github.com/wger-project/flutter/tree/6fc01581fbafce0d3333935ed817c64595863421) | `lib/core/consts.dart` | 39.6 s | 12.1 s · 3.3× | **10.6 s · 3.7×** |

**Warm.** Run the suite again without changing the source.

| App | Tests | `flutter test` | `hottest` file | `hottest` test |
| --- | ---: | ---: | ---: | ---: |
| [lotti](https://github.com/matthiasn/lotti/tree/f2218ea93bae09d4c79080db3abd27542aedf8c9) | 49,761 | 1,550.1 s | **93.7 s · 16.5×** | 188.7 s · 8.2× |
| [plezy](https://github.com/edde746/plezy/tree/b3d4e66da12e340c8653c777f85aef5bb777ad97) | 8,511 | 126.8 s | 21.9 s · 5.8× | **21.5 s · 5.9×** |
| [zulip](https://github.com/zulip/zulip-flutter/tree/c0bbf7621cd2ecd56e042f1af72e968fc5d5b39f) | 3,925 | 29.5 s | 12.8 s · 2.3× | **11.1 s · 2.7×** |
| [mhabit](https://github.com/FriesI23/mhabit/tree/d54493c59eceae4aca8f9f585a41c2189c910aa9) | 2,669 | 60.5 s | 20.2 s · 3.0× | **18.3 s · 3.3×** |
| [wger](https://github.com/wger-project/flutter/tree/6fc01581fbafce0d3333935ed817c64595863421) | 2,200 | 38.9 s | 9.9 s · 3.9× | **8.6 s · 4.5×** |

**Cold.** Clear build outputs and compilation caches before each run.

| App | Tests | `flutter test` | `hottest` file | `hottest` test |
| --- | ---: | ---: | ---: | ---: |
| [lotti](https://github.com/matthiasn/lotti/tree/f2218ea93bae09d4c79080db3abd27542aedf8c9) | 49,761 | 1,770.3 s | **121.6 s · 14.6×** | 231.1 s · 7.7× |
| [plezy](https://github.com/edde746/plezy/tree/b3d4e66da12e340c8653c777f85aef5bb777ad97) | 8,511 | 151.2 s | 44.1 s · 3.4× | **42.7 s · 3.5×** |
| [zulip](https://github.com/zulip/zulip-flutter/tree/c0bbf7621cd2ecd56e042f1af72e968fc5d5b39f) | 3,925 | 36.9 s | 19.7 s · 1.9× | **18.9 s · 2.0×** |
| [mhabit](https://github.com/FriesI23/mhabit/tree/d54493c59eceae4aca8f9f585a41c2189c910aa9) | 2,669 | 72.2 s | 30.7 s · 2.4× | **30.4 s · 2.4×** |
| [wger](https://github.com/wger-project/flutter/tree/6fc01581fbafce0d3333935ed817c64595863421) | 2,200 | 48.9 s | 20.2 s · 2.4× | **17.0 s · 2.9×** |

### Apple M1 Max

A 10-core MacBook Pro with 32 GiB of RAM, one run per runner and scenario.
The `flutter test` times are from November 29, 2026, the one-line-change times from December 12.
hottest ran with default autoscaling and `CI=true`, mostly on [`e208975`](https://github.com/passsy/hottest/commit/e2089751f075c82c9676abd8216e97c052555b09).
Both modes passed 66,835 tests and skipped 231 across the five suites.

**One line changed.**

| App | `flutter test` | `hottest` file | `hottest` test |
| --- | ---: | ---: | ---: |
| lotti | 3,118.8 s | **237.7 s · 13.1×** | 548.6 s · 5.7× |
| plezy | 244.9 s | **40.3 s · 6.1×** | 55.6 s · 4.4× |
| zulip | 53.8 s | **23.5 s · 2.3×** | 27.7 s · 1.9× |
| mhabit | 116.0 s | **38.2 s · 3.0×** | 42.4 s · 2.7× |
| wger | 76.0 s | **21.9 s · 3.5×** | 22.7 s · 3.3× |

**Warm.**

| App | `flutter test` | `hottest` file | `hottest` test |
| --- | ---: | ---: | ---: |
| lotti | 3,093.8 s | **236.9 s · 13.1×** | 603.9 s · 5.1× |
| plezy | 237.0 s | **31.9 s · 7.4×** | 46.3 s · 5.1× |
| zulip | 53.2 s | **19.3 s · 2.7×** | 23.4 s · 2.3× |
| mhabit | 115.3 s | **33.6 s · 3.4×** | 40.3 s · 2.9× |
| wger | 75.6 s | **18.9 s · 4.0×** | 24.0 s · 3.2× |

**Cold.**

| App | `flutter test` | `hottest` file | `hottest` test |
| --- | ---: | ---: | ---: |
| lotti | 3,498.9 s | **259.2 s · 13.5×** | 545.0 s · 6.4× |
| plezy | 266.1 s | **64.4 s · 4.1×** | 75.1 s · 3.5× |
| zulip | 64.0 s | 54.3 s · 1.2× | **36.1 s · 1.8×** |
| mhabit | 132.4 s | 141.0 s · 0.9× | **54.6 s · 2.4×** |
| wger | 89.4 s | 32.7 s · 2.7× | **31.5 s · 2.8×** |

In the cold runs, the build hooks took 17.9 s on lotti, 17.3 s on zulip and 52.1 s on mhabit with file isolation, and under 0.1 s each with test isolation, which ran after it.

### Windows on AMD Ryzen 7 7840HS

8 physical cores, 16 logical processors and 15.3 GiB of RAM, one run per runner and scenario.
hottest used default autoscaling and `CI=true`, the warm runs on [`d9efb98`](https://github.com/passsy/hottest/commit/d9efb9811c62398effb2d13d169c8bc8f50aafec).
All runs had matching pass and skip counts with no failures.
File isolation retried one flaky test in the cold and one-line-change runs of wger and lotti, and counts it as passed.

**One line changed.**

| App | `flutter test` | `hottest` file | `hottest` test |
| --- | ---: | ---: | ---: |
| lotti¹ | 4,185.9 s | **570.7 s · 7.3×** | 1,645.7 s · 2.5× |
| plezy | 254.2 s | **90.7 s · 2.8×** | 110.2 s · 2.3× |
| zulip | 68.1 s | **47.6 s · 1.4×** | 60.3 s · 1.1× |
| mhabit | 124.6 s | **89.4 s · 1.4×** | 92.3 s · 1.4× |
| wger | 88.6 s | 106.4 s · 0.8× | **57.7 s · 1.5×** |

**Warm.**

| App | `flutter test` | `hottest` file | `hottest` test |
| --- | ---: | ---: | ---: |
| lotti¹ | 3,718.8 s | **657.8 s · 5.7×** | 1,441.2 s · 2.6× |
| plezy | 238.0 s | **66.0 s · 3.6×** | 92.0 s · 2.6× |
| zulip | 66.3 s | **38.8 s · 1.7×** | 47.0 s · 1.4× |
| mhabit | 127.0 s | **66.5 s · 1.9×** | 73.8 s · 1.7× |
| wger | 88.8 s | **42.1 s · 2.1×** | 45.4 s · 2.0× |

**Cold.**

| App | `flutter test` | `hottest` file | `hottest` test |
| --- | ---: | ---: | ---: |
| lotti¹ | 3,975.8 s | **599.1 s · 6.6×** | 1,428.1 s · 2.8× |
| plezy | 375.8 s | **114.9 s · 3.3×** | 126.4 s · 3.0× |
| zulip | 141.9 s | **65.4 s · 2.2×** | 71.6 s · 2.0× |
| mhabit | 283.9 s | **224.8 s · 1.3×** | 230.2 s · 1.2× |
| wger | 156.1 s | 113.6 s · 1.4× | **92.9 s · 1.7×** |

¹ A single `flutter test` run of lotti came close to exhausting the commit limit of this machine and was stopped. So `flutter test` ran the suite in four groups of files one after another, and the time is their sum.
hottest ran the whole suite at once.
Lotti’s first test-isolation run failed during recorder cleanup. We [fixed the teardown race](benchmark/README.md#lotti-on-windows) and repeated only test isolation.

See the [Windows fixture patches](benchmark/README.md#patches).

### GitHub Actions

**Cached.** Keep build outputs and caches but give source files new modification times to simulate a fresh checkout. See [On CI, with a cache](#on-ci-with-a-cache).

| App | Tests | `flutter test` | `hottest` file | `hottest` test |
| --- | ---: | ---: | ---: | ---: |
| [plezy](https://github.com/edde746/plezy/tree/b3d4e66da12e340c8653c777f85aef5bb777ad97) | 8,511 | 603.0 s | **83.8 s · 7.2×** | 141.4 s · 4.3× |
| [zulip](https://github.com/zulip/zulip-flutter/tree/c0bbf7621cd2ecd56e042f1af72e968fc5d5b39f) | 3,925 | 172.6 s | **53.0 s · 3.3×** | 85.4 s · 2.0× |
| [mhabit](https://github.com/FriesI23/mhabit/tree/d54493c59eceae4aca8f9f585a41c2189c910aa9) | 2,669 | 286.8 s | **80.9 s · 3.5×** | 101.4 s · 2.8× |
| [wger](https://github.com/wger-project/flutter/tree/6fc01581fbafce0d3333935ed817c64595863421) | 2,200 | 222.1 s | **42.2 s · 5.3×** | 51.4 s · 4.3× |

**Cold.** Start without build outputs or compilation caches.

| App | Tests | `flutter test` | `hottest` file | `hottest` test |
| --- | ---: | ---: | ---: | ---: |
| [plezy](https://github.com/edde746/plezy/tree/b3d4e66da12e340c8653c777f85aef5bb777ad97) | 8,511 | 598.8 s | **109.0 s · 5.5×** | 163.4 s · 3.7× |
| [zulip](https://github.com/zulip/zulip-flutter/tree/c0bbf7621cd2ecd56e042f1af72e968fc5d5b39f) | 3,925 | 175.9 s | **67.4 s · 2.6×** | 105.7 s · 1.7× |
| [mhabit](https://github.com/FriesI23/mhabit/tree/d54493c59eceae4aca8f9f585a41c2189c910aa9) | 2,669 | 292.2 s | **103.8 s · 2.8×** | 130.3 s · 2.2× |
| [wger](https://github.com/wger-project/flutter/tree/6fc01581fbafce0d3333935ed817c64595863421) | 2,200 | 227.6 s | **55.3 s · 4.1×** | 68.0 s · 3.3× |

### Methodology for the M5 Max and GitHub Actions medians

- **Machines.** Apple M5 Max with 18 logical CPUs and 64 GiB of RAM, and GitHub Actions `ubuntu-latest` with 4 vCPUs and about 16 GiB. Each CI job matched its baseline CPU model.
- **Samples.** Median of three timed runs per hottest mode on [`7ed427f`](https://github.com/passsy/hottest/commit/7ed427fb14f72d72ef8315f591cbe949b326a716), with default autoscaling. The December 12, 2026 `flutter test` baselines use two Mac runs per scenario for the four smaller apps and one for lotti and each [CI baseline](https://github.com/passsy/hottest/actions/runs/48985302208).
- **Validation.** A separate reference run compares test names and outcomes. Timed runs must exit successfully with matching pass and skip counts. The [fixture patches](benchmark/patches/) control test dependencies. Since the baseline, two lotti layout tests have been updated to load app fonts and use corresponding card widths. Their assertions are unchanged.
- **SDKs.** [Pinned app and Flutter revisions](benchmark/fixtures.json) include lotti on 3.47.9 with `--exclude-tags=eval-live`, plezy on 3.47.1, zulip on `a29b620`, mhabit on 3.47.9 and wger on 3.50.1.
- **Excluded trials.** One lotti file-mode edit trial failed a speech-playback assertion. The complete three-run set was repeated. The original set is marked `included=no` in the data.
- **Data.** [Individual timings and worker counts](benchmark/samples.csv) · [Benchmark instructions](benchmark/README.md) · CI runs for [plezy](https://github.com/passsy/hottest/actions/runs/49170297312), [zulip](https://github.com/passsy/hottest/actions/runs/49170300055), [mhabit](https://github.com/passsy/hottest/actions/runs/49170302788), [wger](https://github.com/passsy/hottest/actions/runs/49170305269).

</details>

---

## How `hottest` cuts out the waiting

Instead of changing how you write tests, `hottest` changes how the runner spends its time:

### 1. Warm workers, adaptive scaling, and longest-first scheduling
`flutter test` starts a new `flutter_tester` OS process for every single test file.

`hottest` starts as a native executable (no `flutter` CLI boot lag), keeps a pool of warm `flutter_tester` and Dart VM workers alive, and runs each test file in its own fresh lightweight engine or isolate. Using timings from earlier runs, it runs **failed files first** (so you see red immediately) and schedules the **longest files first** so workers finish together. Once every file has an owner, workers that finish their last file shut down to release memory. Watch mode keeps them ready for the next run. If one giant test file dominates a run, `hottest` names it and suggests [running its tests in parallel](#run-the-tests-of-one-file-in-parallel) or splitting it.

By default, `hottest` starts at three-quarters of available CPU cores (two on a 2-core machine, capped by available RAM for Flutter, and respecting Linux cgroup CPU and memory limits) and **scales workers automatically** during the run: adding workers when the CPU has room, soft-parking warm workers when the CPU saturates, and retiring or recycling Flutter workers to stay within the memory other processes leave over (down to a single worker if needed). On macOS, `hottest` reads kernel memory pressure (`kern.memorystatus_vm_pressure_level`) and counts cold inactive pages under `normal` pressure without retiring active workers until workers alone exceed physical RAM minus the OS reserve. Pass `-j` / `--workers` to set a ceiling (low memory can still reduce it), or pass `--no-memory-guard` (or set `HOTTEST_MEMORY_GUARD=off`) to disable RAM limits on worker count and size-based worker recycling while keeping the 200-engine cap. Watch mode scales too, but leaves room for your editor: it starts with 55% of the cores (two on a 2-core machine), aims for about 80% CPU of the whole machine, and keeps added workers for the next run.

### 2. Incremental compilation and three-level kernel caching
`hottest` runs native build hooks first, then builds one combined test entrypoint and compiles incrementally from `build/hottest/entry.dill`—or skips compilation altogether when nothing changed. Flutter test assets are bundled in parallel with compilation, and only when `pubspec.yaml`, `pubspec.lock`, or an asset changes.

When `build/` is empty (a new `git worktree`, a fresh clone, `flutter clean`, or a CI job), `hottest` falls back to its shared cache in `~/.cache/hottest`:
- **Shared project kernel** (`~/.cache/hottest/kernel`), keyed by relative package path in the repository, SDK path, compile flags, and `pubspec.lock`—not the checkout path. Project libraries compile under a virtual root (`org-dartlang-root:///`) so every checkout of the same project reuses the kernel, while test files keep their real paths so stack frames and `Platform.script` work as expected. On macOS (APFS), cached kernels are copy-on-write cloned instead of taking disk space twice. Test timings are cached per project independently of SDK, flags, or lockfile so longest-first scheduling survives upgrades.
- **Per-package kernels** (`~/.cache/hottest/packages`), shared across projects on the same SDK, so a `pubspec.lock` update or a new project still skips recompiling unchanged pub.dev and SDK packages and compiles only your code.

### 3. Hot-reloading `--watch` mode
Keep `hottest --watch` running while you code. Both the compiler and the workers stay alive. Save a file in your project, a path dependency, the pub cache, or even the Flutter SDK, and `hottest` compiles just the diff and **hot-reloads it straight into the running workers**. A save during a run interrupts it: tests that still run after two seconds are stopped, and what did not run yet follows with your change. After five interrupted runs in a row that kept a test file from completing, the next run with it finishes first. A test that opens the saved file itself through `dart:io` is not interrupted, as it may be the one that writes it. Changes that can't safely hot-reload (like a modified `final` initializer), asset edits, or `pubspec.lock` / `package_config.json` updates restart the workers automatically. Press `Enter` to rerun, type text to change the `--name` filter, `a` to drop it and run all tests, or `q` or `Ctrl+C` to quit. An asset or lockfile that a test changes in every run restarts only once.

A save reruns only the test files that need the saved file through their imports, exports, parts or `flutter_test_config.dart`. Linked packages count too. `Enter` and a new filter run all matching tests, and so does a save when `hottest` can't tell what it affects. Tests that start another Dart program (`spawnHybridUri`, `Isolate.spawnUri`, or `Process.run` with a Dart executable or one from a variable) rerun on every save that can reach that program. `hottest` finds them by a text search. It misses a script that starts Dart and a program that finds test files by itself, like `dart test test/integration/`. Press `Enter` after a change of those.

Files that a test reads by their path count too: goldens, JSON fixtures, a listed directory or a file that does not exist yet. `hottest` notes what each test file opens through `dart:io` and reruns it when one of those changes in your project or a linked package. It leaves out `build/`, `.dart_tool/`, `.git/` and the images of failed goldens, and does not see reads of child processes, of isolates that a test spawns, of native code or below `IOOverrides` of the test. Of a listed directory, it misses changes of files that a symlink in it leads to. A test file that writes the files it reads reruns once, then `hottest` says so and waits for the next change. A `.png` that a test file writes while it runs, like a golden it updates, reruns nothing.

See [How hottest caches kernels](doc/kernel_cache.md) for cache internals and [Ideas we tried and dropped](doc/discarded_ideas.md) for why we stopped splitting slow files automatically and which cache hits made compilation slower.

---

## Isolation and shared state

By default (`--isolation=file`), `hottest` runs every test file in its own fresh lightweight Flutter engine (`Spawn`) or Dart isolate (`Isolate.spawn`) inside warm workers, resetting `Directory.current` between files. A file's tests run strictly in order in that engine or isolate, matching `flutter test` and `dart test` (`setUpAll`, `tearDownAll`, and intra-file state behave the same), while files stay isolated from each other and share the compiled kernel and warm JIT.

- **`--isolation=test`:** Runs every test in its own fresh lightweight Flutter engine or Dart isolate. Tests within a file can run in parallel across workers (useful when one large file stalls a run), and hidden order dependencies fail reliably on every run. `setUpAll` and `tearDownAll` run per test, so they are costly here. A file with a `tearDownAll`, or an `addTearDown` inside a `setUpAll`, stays on one worker, as two workers can't share a resource like a fixed port. To find out, hottest first runs one test of each `setUpAll` on one worker. A `setUpAll` that calls `addTearDown` only sometimes can still overlap. Files without `setUpAll` and `tearDownAll` run in parallel right away. A file with [`// hottest: parallel`](#run-the-tests-of-one-file-in-parallel) does too.
- **`--isolate-fonts`:** `flutter_tester` shares its native `FontCollection` across spawned engines with no API to unload fonts ([flutter/flutter#78997](https://github.com/flutter/flutter/issues/78997), [flutter/flutter#186925](https://github.com/flutter/flutter/issues/186925), [passsy/hottest#39](https://github.com/passsy/hottest/issues/39)), so fonts loaded via `FontLoader` / `loadFontFromList` persist across files by default to keep workers warm. Pass `--isolate-fonts` to recycle font-dirty Flutter workers at the active isolation boundary if a suite mixes custom font loading with tests that rely on Flutter's default square Ahem test font. Fonts count wherever they are loaded: in a `flutter_test_config.dart`, a `main()`, a test or a `tearDownAll`. Files keep sharing a worker when their common `flutter_test_config.dart` loads the fonts before it calls `testMain`.
- **Failure diagnosis and flake detection:** Under `--isolation=file`, each failed test is rechecked once alone in a fresh engine or isolate. If the first test of a file or part (or one whose worker crashed or hung) passes on rerun, it is reported as **flaky**. If a test fails after earlier tests in its file and passes alone, it **stays failed** (exit 1) so intra-file state leaks don't turn CI green, and for Flutter tests `hottest` lists the exact Flutter settings that differed at its start (such as `view.devicePixelRatio`, `view.physicalSize`, locale, text scale, brightness, platform override, or `timeDilation`). Under `--isolation=test`, every test already runs alone so failures are final without replay.
- **Network access:** Non-loopback HTTP requests are blocked by default in all tests (widget tests keep Flutter's HTTP mock; `localhost` / loopback stays reachable). Pass `--allow-network` to allow external network access.

### Run the tests of one file in parallel

By default, one worker runs all tests of a file in order, so a single big file can hold up the run.
If its tests don't depend on each other, say so at the top of the file, on a line of its own and with only other `//` comments above it:

```dart
// hottest: parallel
import 'package:test/test.dart';
```

- With `--isolation=file`, hottest splits the file into up to 32 parts that run on different workers.
  Each part runs like a test file of its own, in a fresh engine or isolate, with its tests in order and its own `setUpAll` and `tearDownAll`.
  That suits thousands of tiny tests, which would spend more time starting engines with `--isolation=test`.
- With `--isolation=test`, workers share the file right away, even with a `tearDownAll`.

Several copies of the setup run at the same time, so a server has to pick a free port and a database needs a file of its own.
hottest can't check that.
With a fixed test selection and order, the split is the same on every machine.
Only tests in the same part share in-memory state.
Adding a test or using `--name` can move a test to a different part.
If parts share a file or database, the result can still depend on which part runs first.
hottest suggests the comment when a file holds up the run.

### Finding order-dependent tests with `--isolation=test`

`flutter test` and default `hottest` (`--isolation=file`) run the tests of a file one after another in the same isolate.
A test can then pass only because an earlier test in its file left something behind: a static field, a singleton, a logged-in user, a mocked platform channel, or a changed `view.physicalSize`.
Running `hottest --isolation=test` starts every test fresh, so those hidden dependencies fail on every run:

```dart
late final Database db;

void main() {
  test('opens the database', () async {
    db = await Database.open(); // only this test sets it
  });

  test('reads a user', () async {
    expect(await db.user(1), isNotNull); // fails with --isolation=test: db was never set here
  });
}
```

Make each test set up what it needs and clean it up with `addTearDown` (or `setUp` / `setUpAll`).

### Compatibility

`hottest` supports `flutter_test_config.dart`, golden files (including custom `goldenFileComparator`s), `@TestOn`, `@Timeout`, `@Skip`, `@Tags`, `dart_test.yaml` (`timeout`, `test_on`, `skip`, and tag overrides), native build hooks, pub workspaces, custom test bindings (sharing one worker pool), and **macOS, Linux, and Windows**. It runs projects on **Flutter 3.19 / Dart 3.3 and newer**, using the Flutter SDK `pub get` ran with (or `dart` on `PATH` for pure Dart packages; override with `--flutter-sdk`, `--dart-sdk`, `--flutter-command`, etc.).

---

## Install

### Native executable (recommended)

On macOS and Linux:

```bash
curl -fsSL https://raw.githubusercontent.com/passsy/hottest/main/install.sh | sh
```

On Windows, in PowerShell:

```powershell
irm https://raw.githubusercontent.com/passsy/hottest/main/install.ps1 | iex
```

The installer downloads the native binary from the latest GitHub release into `~/.hottest/bin`, verifies it against `SHA256SUMS`, and adds it to your `PATH`.
Update with `hottest upgrade`, or go back to an earlier release with `hottest upgrade 0.2.0` (the installer takes `HOTTEST_VERSION=0.2.0` for the same).
Once a day, hottest checks GitHub for a new release and mentions it after a run.
It never updates itself, never checks on CI or without a terminal, and `HOTTEST_NO_UPDATE_CHECK=1` turns the check off.

### From a checkout (to hack on `hottest`)

Symlink `bin/hottest` so it compiles and caches a native executable in `~/.cache/hottest` (rebuilding automatically when you edit `hottest`):

```bash
dart pub get
ln -s "$PWD/bin/hottest" ~/.local/bin/hottest
```

*(Prefer this over `dart pub global activate --source path .`, which recompiles from source on every run and adds about 5 seconds per start.)*

### With `dart pub`

`dart pub global activate hottest` works on every platform Dart supports, including platforms without a prebuilt release binary like Windows on Arm.
Each invocation boots a Dart VM (~0.15 s): unnoticeable on CI, slightly noticeable in a local terminal.

### Running tests

No changes to your project's `pubspec.yaml` or tests are needed:

```bash
cd my_flutter_app

hottest                               # run all tests in test/
hottest --isolation=test              # isolate & parallelize every test across workers
hottest --timeline                    # visualize how workers share the tests
hottest --watch                       # hot-reload on every save
hottest --live=workers                # hide the latest tests beside each file bar
hottest --live=log                    # the long log CI gets, also in your terminal
hottest --skip-unchanged              # only what changed or failed
hottest --watch --name="checkout"     # only matching tests
hottest test/widgets test/a_test.dart # specific paths
hottest e2e                           # tests in another folder
```

In an interactive terminal, exited workers disappear from the table and count towards **off** in the summary. Remaining workers keep their IDs. **TESTS** and the bar show completed tests in the current file. **LEFT** includes the running test and the rest of the file. With `--isolation=test`, workers can share a file. Each then shows the tests it completed itself and an even share of those left, as they take them one by one. An **idle** worker can take work. A **parked** worker is paused by automatic scaling.

**LATEST** shows the latest tests of each worker beside its file bar, `--live=workers` hides it. `╴` is a test below 100 ms, `─╴` one below a second, and each further second adds a `─`. Green passed, yellow was skipped, red failed, and the running test has no color yet. A test that runs longer than 5 s turns yellow with the note `(slow)`. **T/s** counts the tests of the last second. The **DONE** bar still tracks the file. The view falls back to the worker view below 55 columns (and to a compact running list on very small terminals). Add `--timeline` separately to save the HTML report.

**CPU** shows active cores divided by available cores, so `16.4/32` means 16.4 cores in use out of 32. It counts hottest, its workers, and the programs your tests start. `machine 78%` next to it is the whole machine, including other apps, or the container when it has a CPU limit. Scaling goes by that number. When the worker count changes, the view shows the reason for 10 seconds. Memory is shown in GB—physical footprint on macOS (including compressed pages, like Activity Monitor), the larger of working set and private commit on Windows, and resident memory (RSS) on Linux. The total includes the coordinator, sampled workers, and their subprocesses, so shared pages can count more than once. **AGE** is the time spent on the current test (shown on wider terminals).

Several `hottest` can run in one project at the same time:

- Runs and `--watch` of different test files or folders, like `hottest --watch test/login` next to `hottest --watch test/cart`.
- Runs next to a `--watch`, also of the same tests.

A second `--watch` of tests that are already watched exits with an error. It goes by the paths: `hottest --watch` covers all of `test/`, also with a `--name` filter.

Each failed test shows up above the live view with the path of its log in `build/hottest/failures/`, which holds the errors, the output and a command to rerun the test. In `--isolation=file`, a failed test then runs again alone. That run gets its own `.recheck.log`. Failures of `setUpAll` and `tearDownAll` get their own logs, listed after the run. Files that don't compile or load have no log, their errors are printed in full.

The folder shows the last result of each test, whichever run or `--watch` it comes from. A test that passes loses its log, one that did not run keeps it, for example with `--name` or when its `setUpAll` failed. The logs of tests and test files that no longer exist are removed too. So when a test that failed in a `--watch` passes in a run next to it, the log that the `--watch` shows is gone.

When the output is redirected, hottest prints a short log for scripts and coding agents, unless it detects CI. A failure is the test and its log file, which has the errors, the output and a command to rerun it. Startup steps get a line when they take 2 s or more, and longer runs one every 30 s with how far they are. Every 30 s, a test gets one when it runs for more than 30 s and twice as long as usual:

```text
✗ test/cart_test.dart:14 "total adds the shipping" (8ms)
  build/hottest/failures/test_cart_test__total_adds_the_shipping_1f0a3c.log
Result: ✗ 1 failed  ✓ 95 passed  in 1.8s, now running the failed test alone to see if it is flaky (--isolation=test skips this)
✗ test/cart_test.dart:14 "total adds the shipping" failed again (9ms)
  build/hottest/failures/test_cart_test__total_adds_the_shipping_1f0a3c.recheck.log
✗ 1 failed  ✓ 95 passed  in 1.9s on 8 workers
```

Hottest shows `setUpAll` and `tearDownAll` under their group names in the live view and timeline.
Each hook has its own duration and uses the group's timeout (30 seconds by default).
A slow setup no longer adds to the first test's time.
With `Timeout.none`, file isolation still has a safety limit for stalled workers.

- With the default `--isolation=file`, a failed `setUpAll` blocks the group's remaining tests.
  Parts of a parallel file that start later skip that setup.
  Parts already running may have tried it too.
  With `--isolation=test`, each test runs its own setup, so a thrown error blocks only that test.
  A setup that crashes its worker or hangs blocks the rest of the group in either mode.
  The report lists the blocked tests as skipped and names the failed hook.
- If `tearDownAll` fails, the run fails and completed test results stand.
- If a hook times out, hottest stops the worker.
  A timed-out setup blocks the rest of its group without another attempt.
  Cleanup in the stopped worker cannot be guaranteed.
  Unaffected siblings can still run.
- JSON reports mark passing hooks as hidden.
  JUnit includes their time in the suite and lists only failed hooks as test cases.
  With `--isolation=test`, repeated runs of a group's hook share one entry with their combined time.

Before failed tests run again alone, `Result:` counts only tests. `Result:` excludes files that fail to compile or declare their tests. Hottest reports those files at the end, or before the tests in `--watch`.

Coding agents should use `hottest --skip-unchanged --isolation=test` while they work on the code or run only some tests. It can run tests within a file in parallel and does not run failed tests a second time. At the end, one `hottest --skip-unchanged` runs the tests of a file in order, like `flutter test`. It runs all selected files again then, as a result only counts for the mode it ran with and replaces the one of the other mode.

With `--watch`, it also says when a run starts and ends, and what is fixed. Save a file and wait for the next line with `done:`:

```
12:16:12  cart.dart changed (compiled in 7ms, reloaded in 151ms)
✗ test/cart_test.dart:14 "total adds the shipping" (8ms)
  build/hottest/failures/test_cart_test__total_adds_the_shipping_1f0a3c.log
fixed: 3 in test/cart_test.dart
still failing: 1 in test/cart_test.dart
12:16:13  done: ✗ 1 failed  ✓ 11 passed  in 0.9s on 4 workers  (2 of 8 test files)  (filter: all)  => 1 of 96 tests fail
```

The end after `=>` is the state of all tests that match the filter, also of those that did not need to run again. It is missing while some have no result yet, as with `--total-shards`, and when Enter ran the old code because the last change does not compile. Tests that failed for the first time since they last passed count in a line `new failures:`.

After `interrupted:` or `outdated:`, as a file changed during the run, a line with `done:` always follows, usually after another run. Only the end of hottest can come first: `stopped` is the last line then, also after an error. Saving a file that no test imports or reads prints nothing.

On CI (when `CI`, `TF_BUILD`, `TEAMCITY_VERSION`, `JENKINS_URL` or `CODEBUILD_BUILD_ID` is set), hottest prints a longer log. In a container, pass `CI` into the container or use `--live=log` to get the long log. Runs with the long log write no failure files. With `--watch`, the log stays short, but a failed test also prints its errors.

In the long log, each startup step prints a line with its duration (plus a progress line if a step takes 2 s or more), and compiling also notes where the kernel came from (or that nothing changed). During the tests, a line prints each second whenever the test or worker counts change—showing finished, failed, and running tests, active/parked workers, estimated time left, CPU cores and how busy the machine is, memory used, and free memory. Failures print with their errors as they happen. Failed tests that run again get no line of their own, the failures at the end say which were flaky or passed alone. Worker scaling prints with its reason, and any test running longer than 20 s prints a line every 10 s until it finishes. A timing, CPU, and peak-memory breakdown prints at the end (elsewhere with `--verbose`).

Standard flags match `flutter test` and `dart test`: `-n`/`--name`, `-t`/`--tags`, `-x`/`--exclude-tags`, `--exclude`, `-j`/`--workers` (`--concurrency`), `--total-shards`, `--shard-index`, `--test-randomize-ordering-seed`, `--file-reporter=json:<path>`, `--file-reporter=junit:<path>`, `--coverage` (`--coverage-path`), `--dart-define`, `--dart-flags`, `--allow-network`, `--flutter-command="puro flutter"`, and more. Run `hottest --help` for the full list.

<details>
<summary><strong>Full CLI reference (<code>hottest -h</code>)</strong></summary>

```text
Executes tests of a Dart or Flutter project as efficiently as possible.

Usage: hottest [options] [paths...]

Without paths, it runs all tests in test/. Paths may name test files or folders
anywhere in the project, like e2e/.

"hottest" runs tests in two modes. "--isolation=file" (default) runs the tests
of a file one after another, exactly like "dart test" / "flutter test", with
shared memory in the same isolate.
"hottest --isolation=test" runs each test in its own isolate. This prevents
accidental shared memory between tests and allows the workers to run all tests
in parallel.
Neither mode is "better". Try both and use whichever makes the tests in your
project run faster.

Run
  --isolation=<file|test>
    file: executes files in parallel, but the tests within a file sequentially.
    All tests of a file share a fresh isolate or engine, like "flutter test"
    (default). Files with the comment // hottest: parallel are split into parts.
    test: every test is executed in a fresh isolate or engine. Best
    parallelization due to full isolation.
    Limitation of test: files with a tearDownAll are expected to share a
    resource and will not be split across multiple workers, unless they have the
    comment // hottest: parallel.

    Neither mode is better than the other. Try both and see what runs faster for
    your code base.
    --isolation=file can be faster for thousands of tests that complete in
    1-2ms, files with a slow setUpAll, or widget tests loading fonts.
    --isolation=test is usually faster when many slow tests (e.g. widget tests)
    share a single test file.
  --isolate-fonts
    Recycle Flutter workers that loaded custom fonts (FontLoader /
    loadFontFromList) before the next file (--isolation=file) or test
    (--isolation=test). Off by default for speed. This is slow because it can
    require a new worker process. But it exposes tests that depend on fonts
    loaded by earlier tests. See https://github.com/passsy/hottest/issues/39
  -j, --workers=<n>
    Maximum workers. Low memory can reduce this.
    Default starts at 3 per 4 cores and adapts. Watch mode aims for 80% of the
    CPU.
    Also --concurrency, like flutter test.
  --no-memory-guard
    Disable RAM limits on worker count and size-based recycling (keeps the
    200-engine cap; or set HOTTEST_MEMORY_GUARD=off).
  --allow-network
    Let tests reach the network, which they can't by default. Widget tests keep
    Flutter's mock.
  --dart-define=<KEY=value>
    Like flutter test, repeatable.
  --dart-flags=<flags>
    Flags for the Dart VM of the workers.
  --force-compile
    Compile even when no source changed.
  --watch
    Keep running: hot reload saved files and rerun.
    In a pipe or file, each run ends with a line that says done.
  --skip-unchanged
    Leave out test files whose selected tests all passed or were skipped in an
    earlier run and whose inputs have not changed since. Failed and flaky tests
    always run again.

    hottest checks the size and modification time of the test file and its local
    Dart sources, including path dependencies. It checks the package
    configuration and lockfile and assumes packages in the pub cache are
    unchanged. It hashes ordinary file reads in the project and its path
    dependencies. Directory listings there prevent skipping the test file.
    A file whose test calls spawnUri or spawnHybrid always runs, and so does a
    file with the comment // hottest: no-skip-unchanged.
    Not tracked, so add the comment to tests that depend on them:
    - external programs (like Python) and what they read
    - reads outside the project and its path dependencies, like /tmp or ~/
    - reads of native code, plugins and platform channels
    - environment variables, time and network
    Not with --coverage, --total-shards or --test-randomize-ordering-seed.

Select tests
  -n, --name=<text>
    Only tests whose name contains the text.
  --exclude=<file>[,<file>]
    Leave out these test files.
  -t, --tags=<selector>
    Only tests whose tags match, repeatable. Also --tag.
  -x, --exclude-tags=<selector>
    Leave out tests whose tags match, repeatable. Also --exclude-tag.
  --total-shards=<n> --shard-index=<i>
    Split the tests into n shards and run shard i, from 0.
  --test-randomize-ordering-seed=<n|random>
    Shuffle the tests with this seed.

Report
  --verbose
    Print where the time went.
  --coverage
    Write coverage/lcov.info.
  --coverage-path=<path>
    Write the coverage there instead.
  --live=<timeline|workers|log>
    Show worker progress with their latest tests (timeline, default) or without
    (workers) in interactive terminals. log prints the long log of CI, with a
    line per second, full errors, scaling and slow tests.
    With --watch, or in a pipe or file, a short log links to the full errors.
  --timeline
    Write build/hottest/timeline.html with test spans, worker CPU and memory.
    Refreshes on watch runs.
  --timeline-path=<path>
    Write the timeline there instead.
  --file-reporter=<json|junit>:<path>
    Also write the results to a file, repeatable.

Comments at the top of a test file
  // hottest: parallel
    The tests of this file and their setup can run on several workers at once.
    --isolation=file: splits the file into up to 32 parts. Each part runs like a
    file of its own, with its own setUpAll and tearDownAll. Worth it for a file
    with many independent tests that holds up the run.
    --isolation=test: shares the file between workers even with a tearDownAll.
  // hottest: no-skip-unchanged
    Run this file also when --skip-unchanged would leave it out.

SDK, by default the one pub get ran with
  --flutter-sdk=<folder>, --dart-sdk=<folder>
    The folder of the SDK.
  --flutter-binary=<path>, --dart-binary=<path>
    The flutter or dart executable.
  --flutter-command=<command>, --dart-command=<command>
    A command that runs the SDK, like "puro flutter".

Help
  -h, --help
    Print this.
  --version
    Print the version of hottest.

Commands
  hottest upgrade [version]
    Install the latest release, or that one.
  hottest cache [clean | max-size [size]]
    Show, delete or limit the kernel cache.

Options take their value as --name=<value> or --name <value>. A flag is turned
off with --no-<flag>, and -- ends the options.

Once a day, hottest looks for a new release and says so after a run, not on CI
and not with HOTTEST_NO_UPDATE_CHECK set.

Each failure is printed the moment it happens, with a log file that has its
errors and output. For fast feedback, read the output while the tests run and
start on the first failure, long before the slowest test ends.

While you work on the code, or to run only some tests, use
  hottest --skip-unchanged --isolation=test [paths...]
It leaves out what still passes, runs the tests of a file in parallel and does
not run failed tests a second time. When you are done, run
  hottest --skip-unchanged
once, which runs the tests of a file in order, like flutter test and CI.
```

</details>

`--coverage` writes line coverage for the project's `lib/` to `coverage/lcov.info`.
Like Flutter, hottest uses `package:coverage` to apply `// coverage:ignore-file`, `// coverage:ignore-line` and inclusive `// coverage:ignore-start` and `// coverage:ignore-end` ranges.
An unmatched range marker fails the run unless the whole file is ignored.

A line counts as hit if any worker ran it during the initial run or a passing flaky retry.
Diagnostic reruns of failures are excluded.
If a worker crashes, hits since its last successful snapshot can be lost.

---

### Skipping what already passed

Run `hottest --skip-unchanged` twice.
The first run saves results in `build/hottest/results.json`.
The next run can skip whole test files, even after an edit elsewhere in the project.

```
✓ 67 passed  in 3.1s on 8 workers  (skipped 27 unchanged test files with 180 passed tests)  => all 247 tests pass
```

This is a best-effort optimization for deterministic tests.
Hottest keeps one result per file.
It must cover the same selection, including `--name` and tags, with all selected tests run together and either passed or skipped.
Failures, tests that passed on retry, incomplete runs and files without a matching test run again.

A plain run installs no file recorder and saves no new results.
Before it runs, hottest removes the saved results of the selected files so an interruption leaves them to run again.
It puts back each file's original result if all its selected tests passed or were skipped and the file loaded and finished cleanly.
With `--isolation=test`, a file loses its saved result if a test crashed its worker, even if it passed on retry.
Even a partial run with a name filter, tags or a shard can keep an earlier complete pass.
The next `--skip-unchanged` run checks the original inputs again.

`--watch` without `--skip-unchanged` clears all saved results.
With `--watch --skip-unchanged`, hottest checks the actual declarations at startup and after a restart.
If the selection is ambiguous, it runs everything selected.
Enter and hot reload use the usual watch behavior and invalidate saved results.

Hottest checks the compiler's Dart sources, package resolution, SDK, options such as `--isolation` and `--dart-define`, Flutter assets and ordinary `File` reads in the project and its path dependencies.
A test that reaches them through a symlink outside the project, or with other upper and lower case, always runs.
`--skip-unchanged` assumes packages in the pub cache and the Flutter SDK are unchanged while their versions stay the same, so run without the flag after editing them directly.
Where the VM can't narrow a source change to individual files, more tests run.
Hottest reruns a test file if it finds `spawnUri` or `spawnHybrid` in the file or its project or path dependency sources, since the compiler can miss the program they start.
Within those roots, file system operations beyond ordinary file reads, ambiguous paths such as those with `..`, and incomplete recordings prevent reuse.
A file must exist and be at most 16 MiB for hottest to record its contents.

Hottest can't see the network, environment variables, native code, file timestamps, files outside those roots or what a manually spawned isolate reads.
Reads that bypass the recorder (for example through custom `IOOverrides`) and build outputs under `build/`, `.dart_tool/` and `.git/` are outside its scope.
It may miss a file swapped or edited and restored during a run, or replaced with the same size and modification time.

Hottest can't see the sources of a program the test starts or what that program reads or downloads.
This includes your project's own Dart programs.
If only the program or its inputs change, hottest skips the test.

**If you know the inputs**, link them by reading each file in the test.
You can discard the result.
A synchronous read or an awaited read works in `main()`, `setUpAll`, `setUp` or the test itself.

```dart
test('validates the project config', () async {
  File('bin/cli.dart').readAsBytesSync();
  File('config.yaml').readAsBytesSync();
  final result = await Process.run('dart', ['bin/cli.dart', 'validate', 'config.yaml']);
  expect(result.exitCode, 0);
});
```

Reading `bin/cli.dart` links only that file, without the files it imports.
**If you don't know all the inputs**, add `// hottest: no-skip-unchanged` to the test file, on a line of its own.
Hottest runs it whenever selected.

`--file-reporter` includes only tests run this time.
Leave out `--skip-unchanged` for coverage, sharding or a randomized test order.

## Worker timeline

Run `hottest --timeline` and open `build/hottest/timeline.html` in a browser.
The report works offline.
Each row shows one worker, with test spans colored by file.
Drag across the timeline to zoom or use the + and − buttons.
Search by test name or file and hover over a span or table row to see its result, timing, and why the scheduler picked it.

Under `--isolation=test`, a circle marks **Load balancing** when a worker joins a file whose estimated work per worker exceeds a fair share.
Hover to compare both estimates before the worker joined.
A diamond marks **Work stealing** when all files are claimed and a worker takes queued work from another worker’s file.
Filter by either decision to see when it happened and which workers shared the file.
Tests sent together in a batch share a pick time.

The result belongs to the displayed execution.
Separate diagnostic reruns are omitted.
Gaps mean no test was recorded, even if the worker was busy.
Hover over either resource chart to see CPU and RAM at the nearest sample, taken every 250 ms.
Zooming updates the peaks to cover the visible interval.
Hottest includes the coordinator, workers, and the programs your tests start.
Other usage is the system total minus Hottest, an estimate because per-process memory can count shared pages more than once and samples can differ in timing.
On macOS, physical RAM usage includes non-free cache pages.
On Linux, CPU and RAM reflect applicable cgroup limits.
Very short runs may finish between samples.

`--watch --timeline` replaces the report after each run.
Use `--timeline-path=reports/tests.html` to choose another output file.

## On CI, with a cache

Without a cache, every CI job is a cold run. Cache `~/.cache/hottest` (or `$XDG_CACHE_HOME/hottest` if set) between runs to preserve the last compiled kernel, per-package kernels, and test timings. `hottest` prunes the cache automatically: it keeps the 4 newest project kernels, and drops the least recently used package kernels when the cache grows past 5 GB.
`hottest cache` shows its size, `hottest cache max-size 2GB` sets another limit, and `hottest cache clean` deletes it.
On Windows the cache is in `%LOCALAPPDATA%\hottest`.

```yaml
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: subosito/flutter-action@v2
        with:
          flutter-version-file: pubspec.yaml  # reads environment: flutter:
          cache: true                         # the Flutter SDK and pub cache
      - run: flutter pub get
      - run: dart pub global activate hottest

      - uses: actions/cache/restore@v4
        with:
          path: ~/.cache/hottest
          key: hottest-${{ runner.os }}-${{ hashFiles('**/pubspec.lock') }}-${{ github.run_id }}
          restore-keys: |
            hottest-${{ runner.os }}-${{ hashFiles('**/pubspec.lock') }}-
            hottest-${{ runner.os }}-

      - run: hottest --file-reporter=junit:build/reports/tests.xml  # add --isolation=test if your tests are independent

      - uses: actions/cache/save@v4
        if: always() && github.ref == 'refs/heads/main'
        with:
          path: ~/.cache/hottest
          key: hottest-${{ runner.os }}-${{ hashFiles('**/pubspec.lock') }}-${{ github.run_id }}
```

<details>
<summary><strong>Why the GitHub Actions workflow is set up this way</strong></summary>

- **A fresh key per run (`github.run_id`):** GitHub cache entries can't be overwritten; a fixed key would freeze timings from the very first run forever. `restore-keys` always picks up the newest entry.
- **Separate `restore` and `save` steps with `if: always()`:** The combined `actions/cache` action skips saving on failed jobs, even though failed runs still have fresh kernels and timings.
- **Save only on `main`:** Pull requests restore the default branch's cache and compile only their diff, without filling your repository's 10 GB cache limit and evicting your pub cache.
- **Lockfile hash in the key:** Jobs restore a kernel with matching dependencies first, and fall back to the newest entry after a dependency change so unchanged package kernels still hit.
- **Using `--total-shards`?** Include the shard in both keys (e.g. `hottest-${{ runner.os }}-shard${{ matrix.shard }}-…`) so parallel shards don't race to save under the same key.
- **Checkout paths:** Project libraries compile under a virtual root, so the shared project kernel works across different checkout paths—runners that check out to a random path each time still reuse the project kernel and only recompile the test files (which keep their real paths) and any changed libraries. GitHub runners reuse the same checkout path across jobs, so even test files hit.

</details>

---

## Why this exists

Flutter developers spend far too much time watching `flutter test` boot processes, recompile unchanged packages, and wait on one long file running on a single core.

Warm workers, incremental kernel caches, longest-first scheduling, and parallel per-test isolation shouldn't require a third-party test runner. **I'd love to see the best parts of `hottest` land in `flutter test` and `dart test`.** Until then, give it a spin on your suite and [open an issue](https://github.com/passsy/hottest/issues) with your numbers or ideas.
