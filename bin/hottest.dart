// hottest, a test runner for Flutter.
//
// Replaces `flutter test`:
// - Compiles one entrypoint holding every test file, and only when a source
//   changed. Recompiles are incremental, initialized from the previous dill.
// - Starts N warm flutter_tester workers and hands out single tests,
//   failed last time first, then longest first (from the previous run's
//   timings), so a red result shows up fast and the work balances
//   per test instead of per file.
// - Shows a test's output only when it fails.
// - Kills a worker whose test exceeds the hard timeout and starts a new one.
// - A test that fails is replayed in a fresh worker. When it passes there,
//   it depends on what earlier tests left behind.
// - --watch keeps compiler and workers alive. A file change is compiled
//   incrementally and hot reloaded into the warm workers, which then rerun
//   the selected tests.
// - Bundles the assets into build/unit_test_assets when they changed.
//
// Run from the root of the project, `hottest --help` lists the options.
import 'package:hottest/src/cli/hottest.dart';

Future<void> main(List<String> args) => runHottest(args);
