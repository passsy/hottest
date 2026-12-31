# How hottest caches kernels

hottest compiles all test files into one program, a kernel (`.dill`), and avoids compiling it again wherever it can.
It tries three caches in order and falls back to a cold compile only when all three miss.

All checkouts of a project share its kernel: a new worktree, a fresh clone or a CI job starts from the one another checkout compiled.
Up to hottest 0.1.0, level 2 worked only for the same checkout path.

## What each kernel file contains

A kernel is compiled Dart code, one entry per library (one `.dart` file plus its `part`s).
Nothing is tree-shaken: a library is in the kernel if any test reaches it through imports, and then it's in there completely.

hottest writes `build/hottest/entry.dart`, which imports every test file of the run and calls their `main()`.
Compiling that one file yields one program, `entry.dill`, that holds every test file and everything they import.
The workers run that same program and pick the test files to run.

| Source | `build/hottest/entry.dill` | `kernel/<key>.dill` | `packages/<pkg>-…dilp` |
| --- | --- | --- | --- |
| hottest's generated `entry.dart`, `worker.dart`, `hybrid.dart` | yes | yes | no |
| Test files: all files of the run, not one per test | yes | yes | no |
| The project's `lib/` | yes | yes | no |
| Path and git dependencies | yes | yes | no |
| pub.dev packages, like `http` or `riverpod` | yes | yes | one file per package |
| Flutter's packages, like `flutter` and `flutter_test` | yes | yes | one file per package |
| The Dart SDK, `dart:core`, `dart:ui` and so on | no | no | no |

- **`entry.dill`** is the whole program of the last run, minus the Dart SDK.
  For lichess that's 181 test files, its `lib/` and every library of its dependencies that they reach, in one file.
  Running only `hottest test/foo_test.dart` compiles a program with just that test file, into the same `entry.dill`.
- **`kernel/<key>.dill`** is a byte-for-byte copy of `entry.dill`, saved after each compile.
- **`packages/<pkg>-<key>-<hash>.dilp`** holds the libraries of one package that one program reached, for example the 677 libraries of `flutter` that `flutter_test` pulls in.
  `<file>.libraries` next to it lists them.
  These come from a second compile of the whole program with `--split-output-by-packages`, which writes one kernel per package.
  A seed writes the matching `.dilp` files one after another into `entry.dill`, since a kernel file can be a concatenation of several, and the compile then adds the project's code.
- **The Dart SDK** is in none of them.
  It ships with Flutter as `platform_strong.dill`, which the compiler reads and the test runner loads on its own.

## The three levels

| Level | Where | Shared between | Used when | lichess compile |
| --- | --- | --- | --- | --- |
| 1. Build kernel | `build/hottest/entry.dill` | this checkout | every run | nothing changed: 0 ms, one test edited: 2.4 s |
| 2. Project kernel | `~/.cache/hottest/kernel/<key>.dill` | all checkouts of the project | `build/` is empty: new worktree, fresh clone, `flutter clean`, CI job | new worktree: 3.6 s, same checkout: 2.8 s |
| 3. Package kernels | `~/.cache/hottest/packages/` | all projects on the same SDK | `build/` is empty and no checkout compiled this lockfile yet | 7.0 s |
| Cold | | | empty cache or a new Flutter version | 16.5 s |

All numbers are lichess (237 packages, 181 test files, 2381 tests) on an M1 Max with 10 cores, Flutter 3.50.1, hottest `31a14a3` with its default of 7 workers, median of 3.
A new worktree is an rsync copy of the checkout at another path, without `build/hottest`.

Every level only gives the compiler a starting point.
The frontend server compares every library in the kernel with its source file and recompiles the ones that differ, plus everything that depends on them.
A stale kernel therefore costs time, never correctness.
The exception is a kernel compiled with other flags: its unchanged libraries keep the constants of the old `--dart-define`s, so hottest never starts from one.

## Level 1: the build kernel

After each compile the frontend server writes `build/hottest/entry.dill`.
The next run starts from it and compiles only the files that changed.
If neither the sources nor the lockfile nor the flags changed, hottest skips the compiler altogether, based on the size and modification time of every source.

`entry.dill.fingerprint` holds the flags and those sizes and times.
With `--dart-define`s, the names get a suffix, like `entry_1x2y3z.dill`, so each set of defines has its own kernel.
Before a run or `--watch` compiles, it deletes a kernel whose fingerprint is missing or has other flags, as after a Flutter upgrade, and writes the flags for the next one.

## Level 2: the project kernel

A run with an empty `build/` copies the newest project kernel for its key to `build/hottest/entry.dill` and continues from there like level 1.
After each compile it copies its own `entry.dill` back, replacing what was there.

When several runs overlap in one checkout, only the one using `entry.dill` stores a project kernel.
The others can also start from the project kernel. They compile to `entry-2.dill`, `entry-3.dill` and so on, and delete those files when they end.

| Step | Worktree A | Worktree B (new) | `kernel/<key>.dill` holds |
| --- | --- | --- | --- |
| A runs | compiles, writes its `entry.dill` | | A's program |
| B's first run | | no `entry.dill`, copies A's, compiles the difference and its test files | B's program |
| A runs again | starts from its own `entry.dill` | | A's program |
| B runs again | | starts from its own `entry.dill` | unchanged when nothing compiled |

- **B starts from another checkout's kernel only once:** on its first run, after its `build/` was deleted, or with other `--dart-define`s, which have their own kernel.
  From then on it starts from its own.
- **Which kernel B gets:** the last one any checkout with the same key stored, not necessarily A's.
- **`entry.dill` is rewritten** on every compile.
  hottest compiles when the size or modification time of any source of the program, the lockfile, the package config or the native assets changed, or the flags did.
  When nothing changed it skips the compiler and leaves `entry.dill` and the project kernel alone.
  `--watch` uses its own `watch.dill` (or `watch-2.dill` and so on) and never stores a project kernel.

**Key:** SDK path, compile flags including `--dart-define`, the content of `pubspec.lock`, and the current directory relative to the repository root (relevant for a package inside a monorepo).
The checkout path is not part of the key.

A looser key would hit more often, but each hit it adds is slower than the miss it replaces.
Measured on lichess, where a cold compile takes 16.2 s:

| Key without | Situation it would hit | Compile on that hit | Compile on the miss instead |
| --- | --- | --- | --- |
| SDK path, with its version instead | the same Flutter version at another path | 17.8 s | 16.6 s, cold |
| `pubspec.lock`, with the package's name instead | `http`, `intl` or `path` at another version | 17.5 to 17.7 s | 7.7 to 10.9 s from package kernels |

The frontend server finds Flutter's packages or the bumped package at other paths and recompiles about everything, after reading a kernel it can't use.

**Why the path doesn't matter any more.**
A kernel names every library by two URIs.

| Library | Import URI | File URI up to 0.1.0 | File URI now |
| --- | --- | --- | --- |
| `lib/src/foo.dart` | `package:app/src/foo.dart` | `file:///Users/me/app-a/lib/src/foo.dart` | `org-dartlang-root:///lib/src/foo.dart` |
| `test/foo_test.dart` | `file:///Users/me/app-a/test/foo_test.dart` | same | same |

Up to 0.1.0, checkout B found A's `lib/` libraries pointing at A's files.
The compiler saw that `package:app` now resolved elsewhere and recompiled all of them, so A's kernel was useless to B.

hottest gives the compiler a rewritten package config (`build/hottest/virtual_package_config.json`) in which the project's own packages live under `org-dartlang-root:///`, plus `--filesystem-root <repository root>`.
The `lib/` libraries then have the same URI in every checkout, so B reuses A's kernel and recompiles only the `lib/` files whose content differs.

**What stays real:**
- **Test files** keep their `file://` paths, so B always compiles its test files from source.
  That's the gap between 3.6 s in a new checkout and 2.8 s after `rm -rf build` in the same one, where the test files match.
  Caching the test files too would save at most about 1 s.
- **Stack traces:** the VM names library frames by their import URI (`package:app/src/foo.dart:20:22`), never the file URI.
  Test frames show the real path.
- **`Platform.script` and coverage** are unchanged.
  A test that reads its own file through a stack frame, like zulip's `content_test.dart`, finds it.
  That was what broke the first attempt, which made the test files virtual too (`9fb3e33`, reverted in `920deaf`).
- **Compile errors** are mapped back to `lib/src/foo.dart:7:17`.

**Test timings have a looser key.**
The test durations of the last run are stored per project, keyed only by the root package's name and the current directory relative to the repository root, in `kernel/project-<key>.timings.json`.
A new worktree or a run after `rm -rf build` can therefore schedule long files early.
That holds even when the kernel misses, after a dependency bump, a Flutter upgrade or with other `--dart-define`s: timings only order the tests, stale ones can't make a run wrong.
By default, [each file stays on one worker](discarded_ideas.md#split-a-slow-file-across-workers-automatically).
On lichess the tests phase takes 40.2 s with timings and 51.5 s without.

## Level 3: package kernels

A checkout without `build/` whose lockfile no checkout compiled yet misses level 2, and the compile starts from cached kernels of the individual packages instead.
A checkout that has its `build/` stays on level 1 after a lockfile change: the compile starts from its `entry.dill` and recompiles the packages that changed.

- **Content:** one file per package, `<pkg>-<key>-<hash>.dilp`, with the libraries of that package one program reached, listed in `<file>.libraries`.
  Kernels are compiled per library and nothing is tree-shaken.
- **Key:** SDK, compile flags, the package's name and version, and the keys of all its dependencies, transitively.
  A kernel depends on the declarations it was compiled against, so a change anywhere below a package changes its key too.
- **Which packages:** only hosted (pub.dev) and SDK packages.
  Path dependencies, git dependencies and the project itself compile from source here; for them, level 2 is the cache.
- **Seed:** a compile starts from the newest kernel of each package and compiles the rest from source.
- **Fill:** if a package has no kernel holding what the program reached, hottest compiles the whole program a second time, split by package.
  - lichess takes 18.3 s for that, longer than a cold compile, and writes 144 package kernels.
  - On a developer machine the fill runs in the background after hottest exits, at low priority.
    Only the run using `entry.dill` starts it, since the others delete their files on exit.
  - On CI it runs only when the cache is kept (`kernel/` or `packages/` exists), inside the job, at low priority next to the tests.
    A cold lichess CI job took 71.9 s with the fill against 71.4 s without, because the fill ends before the tests do.
  - It always recompiles everything, because compiling only the missing packages crashes the frontend server of Flutter 3.47.
    One missing kernel costs as much as fifty.
- **Markers:** a `.covered` file records that an existing kernel already holds what this program reaches, so the same run skips the fill next time.
  An `.unreached` file records a package the program no longer reaches.

## What a run does

```text
build/hottest/entry.dill exists?   → level 1, compile the diff
else project kernel for this key?  → level 2, compile the diff + the test files
else package kernels?              → level 3, compile the project + uncached packages
else                               → cold
afterwards: store the project kernel (entry.dill only), fill missing package kernels
```

## Scenarios with numbers

| Situation | Level | lichess compile | Total | Note |
| --- | --- | --- | --- | --- |
| Rerun, nothing changed | 1 | 0 ms | 57.2 s | see the oddity below |
| One test file edited | 1 | 2.4 s | 59.4 s | |
| `rm -rf build` in the same checkout | 2 | 2.8 s | 47.1 s | 0.1.0 the same |
| New worktree, same commit | 2 | 3.6 s | 49.6 s | 0.1.0: 7.0 s, 61.9 s from package kernels |
| New worktree, branch changed `constants.dart` and 3 lib files | 2 | 5.5 s | 50.9 s | 0.1.0: 6.9 s, 61.4 s; the importers of `constants.dart` recompile |
| New worktree, `http` bumped | 3 | 7.2 s | 61.9 s | 13 kernels missing, then an 18.3 s fill |
| New worktree, `intl` bumped | 3 | 9.0 s | 63.6 s | 7 kernels missing, then an 18.4 s fill |
| New worktree, `path` bumped | 3 | 10.5 s | 65.1 s | 60 kernels missing, then an 18.4 s fill |
| Cache filled only by another project (wger) | 3 | 10.8 s | 65.3 s | 68 of 144 packages hit |
| Cold, or a Flutter upgrade | cold | 16.5 s | 71.4 s | then an 18.3 s fill, every key changes |

The level 3 and cold runs were measured before test timings had their own key, so their tests took about 51 to 56 s against 42 s on level 2.

## Corner cases

**Two checkouts of one project.** Both share one project kernel per key, and the last run stores its own.
A worktree far from the others restores a kernel further from its code and recompiles more, never more than a cold compile.
A checkout with its own `build/` never reads level 2 at all.

**Two different projects with the same key.** The key has no project name, so two projects at the root of their repositories with identical lockfiles share one project kernel.
That happened with two small test projects that both depend only on googleapis: B restored A's kernel and compiled in 0.6 s, correctly.
For two large projects whose code differs completely, every file would be recompiled, about a cold compile plus reading a useless kernel.

**A library unchanged, but something it depends on changed.** The incremental compiler recompiles the dependents of every changed library, the same as for an edit within one checkout.

**`--dart-define` and flags.** They are part of every key, so each flavor has its own kernels.

**Dependency versions.** The lockfile is part of the level 2 key, although the compiler would notice a bump without it.
A bumped package lives in another pub cache folder, so its `package:` URIs point elsewhere and it and its importers are recompiled.
Keyed by the root package's name instead, a worktree with one bumped dependency hits the older kernel, but compiles in 17.5 to 17.7 s on lichess, against 7.7 to 10.9 s from the package kernels, so the lockfile stays.

**Another copy of the same SDK.** The SDK's path is part of the key, so a checkout that uses the same Flutter version from another folder, like an fvm `.fvm/flutter_sdk` per project, misses level 2 and level 3.
Keyed by the version instead it would hit, but compile in 17.8 s against a cold 16.6 s on lichess.

**`--watch`.** Hot reload and the file watcher work with real paths, so `--watch` compiles without the virtual root.
Switching between `--watch` and a normal run in one checkout recompiles the project's code once.

**A debugger in `lib/`.** The VM now knows `lib/` scripts by their virtual file URI.
An IDE that sets breakpoints by file path wouldn't match them.
hottest has no debugger mode today.

**Path dependencies outside the repository.** The virtual root covers the repository and every relative path dependency inside it.
A path dependency elsewhere keeps its real path, which doesn't change between worktrees anyway.

**Concurrency.** Kernels are written to a temporary file and renamed, so a parallel run never reads half a kernel.
A kernel list that disappears while it's being read counts as a miss.

## Size

Everything is bounded by `hottest cache max-size`, 5 GB by default.
- **Trimming:** package kernels go first, least recently used first.
  `kernel/` keeps the 4 newest project kernels.
- **Project kernels:** one per key, 184 MiB for lichess, where 0.1.0 kept one per checkout path.
- **Package kernels:** 130 MB for lichess's 144 packages, 182 MB for lichess and wger together (204 kernels), since they share 68.
- **Total after lichess alone:** 349 MB with the analysis helper (35 MB).

`hottest cache` shows the sizes, and `hottest cache clean` deletes everything hottest put there.

## Not done yet

- **Partial fill:** filling only the missing packages would make a dependency bump cost seconds instead of 18 s.
  It needs a frontend server that doesn't crash on it, worth trying again on Flutter 3.50.
- **Seed choice:** level 3 seeds the newest kernel of each package.
  When two projects use different parts of one package, like googleapis drive and gmail, the compile penalty is too small to measure, but the project whose kernel isn't the newest triggers one useless fill (4.2 s in the background) until a `.covered` marker settles it.
