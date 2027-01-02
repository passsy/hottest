# Ideas we tried and dropped

Some optimizations made hottest faster on real suites but changed which tests passed.
Others solved problems that disappeared when we changed how workers run tests.
If you’re considering one of these ideas again, here’s what to check.

## Running tests

### Split a slow file across workers automatically

When most workers had finished, an idle worker could take some of the remaining tests from a slow file.
This helped on suites where one file took almost as long as the whole run.
On wger, splitting cut the average of two warm runs on an M5 Max from 10.3 s to 7.8 s.

The hardest failure to detect was a **test that passed**.
Suppose one test changes a singleton and forgets to reset it.
The next test fails in `flutter test`, but passes if another worker picks it up with a fresh singleton.
We could replay a failing file in order, but a passing file gave us no reason to replay it.

We also tried looking for shared setup in the source and remembering which files needed to run in order.
Neither tells us whether two copies of `setUpAll` can safely open the same database or bind the same port at the same time.

With [file isolation](https://github.com/passsy/hottest/pull/42), one worker keeps the file.
If it dominates the run, hottest names it so the author can decide.
Only the author knows whether its tests are independent, so `// hottest: parallel` in the file brings splitting back for that file.
The number of selected tests determines where to split, so an idle worker can't change which tests share in-memory state.
If parts share a file or database, the result can still depend on which part runs first.

### Give every test a fresh engine or isolate by default

[We tried this default](https://github.com/passsy/hottest/pull/38) to expose tests that depend on earlier tests and let workers share a large file.
It also meant running `setUpAll` and `tearDownAll` for every test.
For a group of 100 tests that opens a database once, that meant opening it 100 times.

Starting a fresh engine also adds up when the tests themselves take only a millisecond.
On lotti, roughly 50,000 tests took about 207 s with per-test isolation and 90 s with whole files in warm runs on an M5 Max.
The whole-file run had two [font-related failures](https://github.com/passsy/hottest/issues/39), so those times illustrate the cost of startup only approximately.
We kept `hottest --isolation=test` for finding dependencies and running independent tests in parallel.

### Detect leaks by comparing static fields

`--check-static-state` took snapshots through the Dart VM service.
It could spot a field pointing to a different list, but miss a test adding an item to the same list.
And a changed field alone didn’t tell us whether another test relied on it.

[We removed the flag](https://github.com/passsy/hottest/pull/20) after files got their own isolates.
To check whether a test needs state left by an earlier test, run it with `--isolation=test`.
A pass still can’t tell you whether the test cleans up after itself.

### Keep a worker pool for each Flutter test binding

Two files that install different bindings can clash in a shared isolate.
We used to group files by binding, reserve workers for each group and move spare capacity between pools.

Once each file ran in its own engine, the remaining clashes happened while discovering tests.
[One pool now handles all bindings](https://github.com/passsy/hottest/pull/27).
If a worker can’t declare a file alongside the others, it declares that file alone in a fresh engine.

### Disable assertions for speed

Flutter and its plugins use assertions to run debug-only code.
[With assertions disabled](https://github.com/passsy/hottest/commit/eb30d1cb0e3e6002c2002538ea58092c217c7c7f), 72 tests failed on wger and 565 on Zulip.
We dropped `--no-asserts` so tests keep the debug behavior they expect.

## Reusing compiled code

### Give test files virtual paths across checkouts

A kernel that names files relative to a virtual root can move between worktrees.
But Zulip’s `content_test.dart` reads its own source using a path from a stack frame.
[The virtual path didn’t exist on disk](https://github.com/passsy/hottest/commit/920deafbe2850a1f727aaef5d400f095a5e23ec4).

[The second attempt](https://github.com/passsy/hottest/pull/9) kept real paths for test files and used virtual paths for project libraries.
A new checkout recompiles the tests, and stack frames still point to files the test can open.

### Accept more project kernel cache hits

We tried keying the kernel by SDK version so two installations of the same SDK could share it.
On lichess, compiling from that cache hit took 17.8 s.
A cold compile took 16.6 s.

We also tried ignoring lockfile changes.
After a dependency update, reusing the old project kernel took 17.5–17.7 s.
Starting from cached package kernels took 7.7–10.9 s.

[We kept both the SDK path and the lockfile in the key](https://github.com/passsy/hottest/pull/9).
[Scheduling history](kernel_cache.md) can still cross that boundary because a stale estimate only affects which work starts first.
