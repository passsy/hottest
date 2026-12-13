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

Most of the time spent waiting on `flutter test` has nothing to do with your assertions. The runner boots a fresh `flutter_tester` process for every file, recompiles packages that did not change, re-bundles unchanged assets, and lets a single slow test file stall the rest of your CPU.

`hottest` is a drop-in replacement for `flutter test` and `dart test` that cuts out that overhead without touching your tests or `pubspec.yaml`. Across real open-source Flutter apps, reruns finish **3–4× faster**, and on a 50,000-test suite like `lotti`, a 25-minute run drops to **about 2 minutes**.

```bash
# macOS & Linux
curl -fsSL https://raw.githubusercontent.com/passsy/hottest/main/install.sh | sh

# Windows (PowerShell)
irm https://raw.githubusercontent.com/passsy/hottest/main/install.ps1 | iex
```

```bash
cd my_flutter_app
hottest                             # run everything in test/
hottest --watch                     # hot-reload edits on every save
hottest --watch --name="checkout"   # fast loop on matching tests
```

> [!NOTE]
> `hottest` started as an experiment, but it is production-ready and built for real suites and CI today. The goal is to prove these ideas in practice so the Flutter and Dart teams can bring the best of them directly into `flutter test` and `dart test`.

---

## Real apps, real numbers

Micro-benchmarks are easy to game, so we measured `hottest` against `flutter test` on **five open-source Flutter apps** ranging from 2,200 to 49,761 tests, each on its own pinned Flutter version. A run only counts when every test passes and both runners produce the exact same result, test by test. ([benchmark/](benchmark/README.md) has the scripts and rules to reproduce it.)

- **One line changed:** a function added to the app's most-imported library file, then the whole suite (the edit-and-test loop).
- **Warm:** nothing changed since the last run (the rerun before a commit).
- **Cold:** a fresh checkout with no `build/` folder and no `hottest` caches.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="doc/benchmark-dark.png">
  <img alt="Bar chart of flutter test vs. hottest. After changing one line on an Apple M5 Max: lotti 26 min to 118 s (13.1x), plezy 4.5x, zulip 2.6x, mhabit 3.1x, wger 3.8x. On GitHub Actions with a cache: plezy 29 min to 4 min 50 s (6.1x), zulip 2.0x, wger 5.6x." src="doc/benchmark-light.png">
</picture>

After an edit, `hottest` recompiles only the libraries the change reaches and feeds the tests to warm workers, instead of a new process per file.
A completely cold run still has to compile the suite from scratch, so expect a more modest **1.2–2.7×** speedup there.
On CI, caching `~/.cache/hottest` between jobs lets a run start where the previous one left off (see [On CI, with a cache](#on-ci-with-a-cache)).

<details>
<summary><strong>All numbers: M1 Max, cold runs, Blacksmith runners</strong></summary>

### One line changed (`flutter test` → `hottest`)

| App | Edited file | M5 Max |
| --- | --- | ---: |
| lotti | `lib/features/design_system/theme/design_tokens.dart` | 1540 s → **118 s** · **13.1×** |
| plezy | `lib/services/settings_service.dart` | 128 s → **28 s** · **4.5×** |
| zulip | `lib/api/model/model.dart` | 30 s → **12 s** · **2.6×** |
| mhabit | `lib/common/consts.dart` | 62 s → **20 s** · **3.1×** |
| wger | `lib/core/consts.dart` | 41 s → **11 s** · **3.8×** |

*Median of 2 runs (`lotti` 1 run) on hottest `b936985`, the `edit` scenario of [benchmark/run.dart](benchmark/run.dart).*

### On a developer machine (`flutter test` → `hottest`)

| App | Tests | M5 Max, warm | M5 Max, cold | M1 Max, warm | M1 Max, cold |
| --- | ---: | ---: | ---: | ---: | ---: |
| [lotti](https://github.com/matthiasn/lotti) | 49,761 | 1473 s → **126 s** · **11.7×** | | 3094 s → **247 s** · **12.5×** | 3499 s → 2209 s · 1.6× |
| [plezy](https://github.com/edde746/plezy) | 8,511 | 122 s → **48 s** · **2.6×** | 140 s → 116 s · 1.2× | 237 s → **47 s** · **5.1×** | 266 s → 162 s · 1.6× |
| [zulip](https://github.com/zulip/zulip-flutter) | 3,925 | 29 s → **11 s** · **2.7×** | 37 s → 23 s · 1.6× | 53 s → **17 s** · **3.1×** | 64 s → 34 s · 1.9× |
| [mhabit](https://github.com/FriesI23/mhabit) | 2,669 | 60 s → **17 s** · **3.6×** | 72 s → 55 s · 1.3× | 115 s → **32 s** · **3.6×** | 132 s → 87 s · 1.5× |
| [wger](https://github.com/wger-project/flutter) | 2,200 | 42 s → **8.7 s** · **4.8×** | 51 s → 21 s · 2.4× | 76 s → **15 s** · **5.1×** | 89 s → 33 s · 2.7× |
| **All but lotti** | | **3.0×** | 1.4× | **4.4×** | 1.8× |

### On CI (`flutter test` → `hottest`)

Caching `~/.cache/hottest` between jobs lets CI start where the previous run left off, even on constrained 2-vCPU GitHub Actions runners (where `flutter test` runs one file at a time by default):

| App | Blacksmith 16 vCPU, cached | Blacksmith 16 vCPU, cold | Blacksmith 4 vCPU, cached | Blacksmith 4 vCPU, cold | GitHub Actions, cached | GitHub Actions, cold |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| plezy | 154 s → **56 s** · **2.7×** | 217 s → 129 s · 1.7× | 399 s → **149 s** · **2.7×** | 402 s → 150 s · 2.7× | 1767 s → **290 s** · **6.1×** | |
| zulip | 39 s → **19 s** · **2.0×** | 48 s → 31 s · 1.6× | 90 s → **34 s** · **2.7×** | 91 s → 52 s · 1.7× | 325 s → **161 s** · **2.0×** | 316 s → 158 s · 2.0× |
| mhabit | | | 177 s → **68 s** · **2.6×** | 168 s → 79 s · 2.1× | | |
| wger | 50 s → **11 s** · **4.4×** | 71 s → 27 s · 2.6× | 110 s → **24 s** · **4.5×** | 110 s → 33 s · 3.3× | 553 s → **99 s** · **5.6×** | 541 s → 112 s · 4.8× |

*(Empty cells and `lotti` on CI are still being measured; see [On CI, with a cache](#on-ci-with-a-cache) for the caching setup.)*

</details>

<details>
<summary><strong>Same-parallelism numbers (tuned <code>--concurrency=N</code> vs <code>--workers=N</code>) &amp; methodology</strong></summary>

By default, `flutter test` uses half your logical CPUs while `hottest` uses 3 workers per 4 CPUs. Even when both runners are given **all N logical CPUs**, `hottest` stays **2.2–3.8× faster** on warm reruns (and **13.6–14.7×** on `lotti`):

| App | M5 Max (N = 18), warm | M5 Max (N = 18), cold | M1 Max (N = 10), warm | M1 Max (N = 10), cold |
| --- | ---: | ---: | ---: | ---: |
| lotti | 1529 s → **112 s** · **13.6×** | 1752 s → 1504 s · 1.2× | 3032 s → **207 s** · **14.7×** | 3418 s → 2242 s · 1.5× |
| plezy | 106 s → **38 s** · **2.8×** | 125 s → 116 s · 1.1× | 177 s → **47 s** · **3.8×** | 216 s → 150 s · 1.4× |
| zulip | 29 s → **13 s** · **2.2×** | 37 s → 23 s · 1.6× | 45 s → **18 s** · **2.5×** | 56 s → 31 s · 1.8× |
| mhabit | 54 s → **19 s** · **2.9×** | 68 s → 58 s · 1.2× | 91 s → **35 s** · **2.6×** | 110 s → 89 s · 1.2× |
| wger | to come | 43 s → 19 s · 2.2× | 56 s → **17 s** · **3.2×** | 72 s → 34 s · 2.2× |
| **All but lotti** | to come | 1.3× | **3.2×** | 1.5× |

*`wger` warm on the M5 Max is still to come (the Mac slept during one sample). Same-parallelism numbers are the median of 2 runs (`lotti` 1 run) on hottest `48268b6`. Default M5 Max numbers are the median of 2 runs (`lotti` cold to come); default M1 Max is 1 run; Blacksmith 16 vCPU is the median of 3 runs; other CI columns are 1 run.*

- **Machines:** Apple M5 Max (18 logical CPUs, 64 GiB, macOS 26.5), Apple M1 Max (10 logical CPUs, 32 GiB), Blacksmith `blacksmith-16vcpu-ubuntu-2404` and `blacksmith-4vcpu-ubuntu-2404`, GitHub Actions `ubuntu-latest` (2 vCPUs).
- **hottest commits:** `48268b6` (same parallelism), `7390b4e` (defaults), `1811d4b` (`lotti` on M1 Max), `3964555` (`mhabit` on CI, after fixing a native-library rebuild on Linux).
- **Apps & Flutter versions:** `lotti@f2218ea` on 3.47.9 (with `--exclude-tags=eval-live`, matching its CI), `plezy@b3d4e66` on 3.47.1, `zulip@c0bbf76` on its pinned commit `a29b620`, `mhabit@d54493c` on 3.47.9, `wger@6fc0158` on 3.50.1, installed via [puro2](https://puro2.phntm.xyz).
- **Method:** [benchmark/run.dart](benchmark/run.dart), following [benchmark/README.md](benchmark/README.md). Runners alternate with nothing else running, and `hottest` starts from an empty cache directory.
- **Not included:** apps whose tests already flake under `flutter test` itself.

</details>

---

## How `hottest` cuts out the waiting

Instead of changing how you write tests, `hottest` changes how the runner spends its time:

### 1. Warm workers and longest-first scheduling
`flutter test` starts a new `flutter_tester` OS process for every single test file.

`hottest` starts as a native executable (no `flutter` CLI boot lag), keeps a small pool of warm `flutter_tester` and Dart VM workers alive, and runs each test file in its own fresh lightweight engine or isolate. Using timings from earlier runs, it runs **failed files first** (so you see red immediately) and schedules the **longest files first** so workers finish together. If one giant test file dominates a run while other workers sit idle, `hottest` warns you and suggests splitting it (or opting into `--isolation=test`).

### 2. Incremental compilation and two-tier kernel caching
Instead of compiling each test file separately, `hottest` builds one combined entrypoint and compiles incrementally from the previous kernel, or skips compilation altogether when nothing changed. Test assets are bundled in parallel, and only when `pubspec.yaml`, `pubspec.lock`, or an asset changes.

Kernels live in `~/.cache/hottest`:
- **Per-checkout kernel** (`~/.cache/hottest/kernel`), keyed by checkout path, SDK, compile flags, and `pubspec.lock`. Files keep their real paths just like `flutter test`, so tests that inspect stack frames or `Platform.script` work as expected.
- **Per-package kernels** (`~/.cache/hottest/packages`), so a `pubspec.lock` update, a new `git worktree`, or a clone into a fresh folder still skips recompiling unchanged packages and compiles only your code.

### 3. Hot-reloading `--watch` mode
Keep `hottest --watch` running while you code. Both the compiler and the workers stay alive. Save a file in your project, a path dependency, the pub cache, or even the Flutter SDK, and `hottest` compiles just the diff and **hot-reloads it straight into the running workers**. If a change can't safely hot-reload (like a modified `final` initializer), the workers restart automatically.

See [Ideas we tried and dropped](doc/discarded_ideas.md) for why we stopped splitting slow files automatically and which cache hits made compilation slower.

---

## Isolation and shared state

By default (`--isolation=file`), `hottest` runs every test file in its own fresh lightweight Flutter engine (`Spawn`) or Dart isolate (`Isolate.spawn`) inside warm workers, resetting `Directory.current` between files. A file's tests run strictly in order in that engine or isolate, matching `flutter test` and `dart test` (`setUpAll`, `tearDownAll`, and intra-file state behave the same), while files stay isolated from each other and share the compiled kernel and warm JIT.

- **`--isolation=test`:** Runs every test in its own fresh lightweight Flutter engine or Dart isolate. Tests within a file can run in parallel across workers (useful when one large file stalls a run), and hidden order dependencies fail reliably on every run. Note that `setUpAll` / `tearDownAll` run per test in this mode.
- **`--isolate-fonts`:** `flutter_tester` shares its native `FontCollection` across spawned engines with no API to unload fonts ([flutter/flutter#78997](https://github.com/flutter/flutter/issues/78997), [flutter/flutter#186925](https://github.com/flutter/flutter/issues/186925), [passsy/hottest#39](https://github.com/passsy/hottest/issues/39)), so fonts loaded via `FontLoader` / `loadFontFromList` persist across files by default to keep workers warm. Pass `--isolate-fonts` to recycle font-dirty Flutter workers at the active isolation boundary if a suite mixes custom font loading with tests that rely on Flutter's default square Ahem test font.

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

`hottest` supports `flutter_test_config.dart`, golden files, `@TestOn`, `@Timeout`, `@Skip`, `@Tags`, `dart_test.yaml`, pub workspaces, custom test bindings, and **macOS, Linux, and Windows**. It runs projects on **Flutter 3.19 / Dart 3.3 and newer**, compiling each project with the SDK its `pub get` ran with.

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
hottest --timeline                    # visualize how workers share the tests
hottest --watch                       # hot-reload on every save
hottest --watch --name="checkout"     # only matching tests
hottest test/widgets test/a_test.dart # specific paths
hottest e2e                           # tests in another folder
```

Standard flags match `flutter test` and `dart test`: `--total-shards`, `--shard-index`, `--test-randomize-ordering-seed`, `--file-reporter=json:<path>`, `--file-reporter=junit:<path>`, `--coverage`, `--dart-define`, `--flutter-command="puro flutter"`, and more. Run `hottest --help` for the full list.

---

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
Hottest includes the coordinator and workers.
Other usage is the system total minus Hottest, an estimate because RSS can count shared pages more than once and samples can differ in timing.
On macOS, physical RAM usage includes non-free cache pages.
On Linux, CPU reflects applicable CPU limits and RAM covers the host.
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

      - run: hottest --file-reporter=junit:build/reports/tests.xml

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
- **Checkout paths:** Kernels store absolute test paths like `flutter test`. GitHub runners reuse the same checkout path across jobs so the app kernel stays valid; runners that check out to a random path each time will still reuse the package kernels.

</details>

---

## Why this exists

Flutter developers spend far too much time watching `flutter test` boot processes, recompile unchanged packages, and wait on one long file running on a single core.

Warm workers, incremental kernel caches, and moving tests to idle workers shouldn't require a third-party test runner. **I'd love to see the best parts of `hottest` land in `flutter test` and `dart test`.** Until then, give it a spin on your suite and [open an issue](https://github.com/passsy/hottest/issues) with your numbers or ideas.
