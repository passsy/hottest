import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:hottest/src/cli/cache.dart';
import 'package:hottest/src/cli/options.dart';
import 'package:hottest/src/compile/frontend_server.dart';
import 'package:hottest/src/compile/package_kernel_cache.dart';
import 'package:hottest/src/compile/virtual_packages.dart';
import 'package:hottest/src/package_kernels.dart';
import 'package:hottest/src/progress.dart';
import 'package:hottest/src/project/paths.dart';
import 'package:hottest/src/project/sdk.dart';

/// Kernel of an earlier compile of the project with the same dependencies, in
/// `~/.cache/hottest/kernel`, for a build directory without one: on CI, in a
/// worktree, in a fresh clone.
///
/// The frontend server starts from it and compiles the sources whose content
/// changed, usually a few of the project's. The project's packages have the
/// same names in every checkout, see [VirtualPackages], so all checkouts of
/// the project share one kernel per SDK, flags and lockfile.
/// After a change of the dependencies the compile starts from the package
/// kernels instead, see [PackageKernels]. Caching `~/.cache/hottest` on CI,
/// next to the pub cache, keeps both there.
///
/// The test timings of the last run are kept per project instead, so a run
/// whose kernel misses still starts the longest tests first.
class KernelCache {
  KernelCache(Sdk sdk, Options options) : _file = File(kernelCachePath(sdk, options)), _timings = timingsCachePath();

  final File _file;
  final String _timings;

  /// Copies the cached kernel to [dill], false when there is none.
  bool restore(File dill) {
    if (!_file.existsSync()) {
      return false;
    }
    try {
      dill.parent.createSync(recursive: true);
      cloneOrCopy(_file, dill.path);
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// What the tests took last time, so a build directory without them still
  /// runs the longest first and splits the workers by time.
  static const _timingFiles = ['timings.json', 'set_up.json'];

  void restoreTimings() {
    for (final name in _timingFiles) {
      final cached = File('$_timings.$name');
      final own = File('$outDir/$name');
      if (own.existsSync() || !cached.existsSync()) {
        continue;
      }
      try {
        own.parent.createSync(recursive: true);
        cached.copySync(own.path);
      } on FileSystemException {
        // Without them the tests run in declaration order.
      }
    }
  }

  /// Whether [store] added a kernel, which [storeTimings] trims the cache
  /// for, after the tests instead of before.
  var _stored = false;

  void storeTimings() {
    if (_stored) {
      try {
        // A new project kernel takes from what the package kernels may use.
        trimPackageKernels();
      } on FileSystemException {
        // Another run trims the same files, the next one keeps to the limit.
      }
    }
    for (final name in _timingFiles) {
      final own = File('$outDir/$name');
      if (!own.existsSync()) {
        continue;
      }
      try {
        final temporary = File('$_timings.$name.$pid');
        temporary.parent.createSync(recursive: true);
        own.copySync(temporary.path);
        temporary.renameSync('$_timings.$name');
      } on FileSystemException {
        // The next cold run orders the tests by declaration instead.
      }
    }
  }

  /// Keeps [dill] for the next build directory without one.
  void store(File dill) {
    try {
      _file.parent.createSync(recursive: true);
      // Another run may read the cache meanwhile, so it only ever sees a
      // complete file.
      final temporary = File('${_file.path}.$pid');
      cloneOrCopy(dill, temporary.path);
      temporary.renameSync(_file.path);
      keepNewestKernels(_file.parent, 4);
      _stored = true;
    } on FileSystemException catch (error) {
      warn('Could not cache the compiled tests in ${_file.parent.path}: ${error.message}');
    }
  }
}

/// Deletes all but the [count] newest kernels in [directory], each takes a
/// few hundred megabytes, with the timings that belong to them.
void keepNewestKernels(Directory directory, int count) {
  final kernels = directory.listSync().whereType<File>().where((it) => it.path.endsWith('.dill')).toList()
    ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
  for (final old in kernels.skip(count)) {
    for (final file in directory.listSync().whereType<File>()) {
      if (file.path.startsWith(old.path)) {
        file.deleteSync();
      }
    }
  }
}

/// One kernel per SDK, compile options and lockfile.
String kernelCachePath(Sdk sdk, Options options) {
  final lockfile = File(lockfilePath);
  final key = stableHash([
    // The kernel names the project's test files by their paths below the
    // repository, its packages the same in every checkout.
    _projectDirectory(),
    // The path, not the version: a kernel from another copy of the SDK
    // recompiles Flutter's packages, slower than a cold compile.
    sdk.frontendServer,
    // The defines among them change constants, which a compile from the
    // kernel keeps.
    ...compileFlags(sdk, options),
    // After a change of the dependencies, the package kernels are faster than
    // an older kernel of the project, which recompiles about everything.
    if (lockfile.existsSync()) lockfile.readAsStringSync(),
  ]);
  return '$cacheRoot/kernel/$key.dill';
}

/// The prefix of the test timings of this project, in every checkout, with
/// any SDK, flags and dependencies: they only order the tests.
String timingsCachePath() {
  return '$cacheRoot/kernel/project-${stableHash([_projectDirectory(), packageName()])}';
}

/// Where the tests run, the same in every checkout, see [VirtualPackages].
String _projectDirectory() {
  if (Platform.environment.containsKey('HOTTEST_REAL_PATHS')) {
    return Directory.current.path;
  }
  return VirtualPackages.current.currentDirectory;
}

/// Copies [from] to [to], which must not exist yet. On APFS the copy shares
/// the blocks of [from] until either is written, a kernel takes a few hundred
/// megabytes in each checkout otherwise.
void cloneOrCopy(File from, String to) {
  final clonefile = _clonefile;
  if (clonefile != null) {
    final source = _cString(from.path);
    final target = _cString(to);
    try {
      // CLONE_ACL keeps the ACL of [from], as File.copySync does.
      if (source != nullptr && target != nullptr && clonefile(source, target, _cloneAcl) == 0) {
        return;
      }
    } finally {
      _free(source);
      _free(target);
    }
  }
  // Another file system, another volume, or [to] exists.
  from.copySync(to);
}

/// `clonefile` of macOS, which copies on write on APFS.
final int Function(Pointer<Uint8> src, Pointer<Uint8> dst, int flags)? _clonefile = () {
  if (!Platform.isMacOS) {
    return null;
  }
  return DynamicLibrary.process().lookupFunction<
    Int32 Function(Pointer<Uint8>, Pointer<Uint8>, Uint32),
    int Function(Pointer<Uint8>, Pointer<Uint8>, int)
  >('clonefile');
}();

final Pointer<Uint8> Function(int size) _malloc = DynamicLibrary.process()
    .lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>('malloc');

final void Function(Pointer<Uint8> pointer) _free = DynamicLibrary.process()
    .lookupFunction<Void Function(Pointer<Uint8>), void Function(Pointer<Uint8>)>('free');

/// `CLONE_ACL` of `<sys/clonefile.h>`.
const _cloneAcl = 0x0004;

/// [string] NUL terminated in memory from malloc, for [_free], or
/// [nullptr] when malloc has none.
Pointer<Uint8> _cString(String string) {
  final bytes = utf8.encode(string);
  final pointer = _malloc(bytes.length + 1);
  if (pointer == nullptr) {
    return pointer;
  }
  pointer.asTypedList(bytes.length + 1)
    ..setAll(0, bytes)
    ..[bytes.length] = 0;
  return pointer;
}
