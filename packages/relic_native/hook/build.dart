import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

import 'package:relic_native/src/native_target.dart';

/// Bundles the native library for the target being built.
///
/// A published package carries a prebuilt library per target under
/// `binary/`, so consumers need no toolchain. A source checkout has no
/// `binary/` and compiles with zig instead, and so does a package whose
/// `core` or `backend` user-define is set, since the prebuilt libraries
/// have the defaults.
///
/// A target the package does not support gets no asset and no error, so
/// `dart test` in the workspace stays green on such a host. The Dart side
/// reports the missing library on first use.
Future<void> main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;

    final code = input.config.code;
    final target = NativeTarget.of(code);
    if (target == null) return;

    final packageRoot = input.packageRoot;
    final prebuilt = File.fromUri(
      packageRoot.resolve('binary/${target.directory}/${target.libraryName}'),
    );

    final core = _core(input);
    final backend = _backend(input);
    final File library;
    if (prebuilt.existsSync() && core == null && backend == null) {
      library = prebuilt;
      output.dependencies.add(prebuilt.uri);
    } else {
      try {
        library = await target.build(
          packageRoot: packageRoot,
          outputDirectory: input.outputDirectory,
          cacheDirectory: input.outputDirectoryShared.resolve('zig-cache/'),
          core: core,
          backend: backend,
        );
      } on StateError catch (e, st) {
        throw BuildError(
          message: e.message,
          wrappedException: e,
          wrappedTrace: st,
        );
      } on ProcessException catch (e, st) {
        throw BuildError(
          message: e.message,
          wrappedException: e,
          wrappedTrace: st,
        );
      }
      output.dependencies.addAll([
        packageRoot.resolve('build.zig'),
        packageRoot.resolve('build.zig.zon'),
        ..._sources(packageRoot),
        ..._pathDependencySources(packageRoot),
      ]);
    }

    output.assets.code.add(
      CodeAsset(
        package: input.packageName,
        name: 'relic_native.dart',
        linkMode: DynamicLoadingBundled(),
        file: library.uri,
      ),
    );
  });
}

/// The connection core the `core` user-define picks, `fiber` or
/// `state_machine`, or null for build.zig's default. A set one builds the
/// library from source, which takes zig:
///
/// ```yaml
/// hooks:
///   user_defines:
///     relic_native:
///       core: fiber
/// ```
String? _core(BuildInput input) {
  final core = input.userDefines['core'];
  if (core == null) return null;
  if (core case 'fiber' || 'state_machine') return core as String;
  throw BuildError(
    message:
        'relic_native: user-define core is "$core", not fiber or state_machine.',
  );
}

/// The event loop backend the `backend` user-define picks, one of zio's,
/// or null for build.zig's default. A set one builds the library from
/// source, which takes zig:
///
/// ```yaml
/// hooks:
///   user_defines:
///     relic_native:
///       backend: io_uring
/// ```
///
/// The name is checked here, since zig builds the default backend for a
/// name zio does not have and exits with 0.
String? _backend(BuildInput input) {
  final backend = input.userDefines['backend'];
  if (backend == null) return null;
  if (backend
      case 'poll' || 'linux' || 'epoll' || 'kqueue' || 'io_uring' || 'iocp') {
    return backend as String;
  }
  throw BuildError(
    message:
        'relic_native: user-define backend is "$backend", not poll, linux, '
        'epoll, kqueue, io_uring or iocp.',
  );
}

/// Every file under `src/`, the Zig sources and the vendored Dart DL API,
/// so an edit to any of them rebuilds the library.
Iterable<Uri> _sources(Uri packageRoot) sync* {
  final dir = Directory.fromUri(packageRoot.resolve('src/'));
  for (final entry in dir.listSync(recursive: true)) {
    if (entry is File) yield entry.uri;
  }
}

/// The Zig sources of every `.path` dependency in build.zig.zon, so an
/// edit in a checkout the package points at rebuilds the library. A
/// published package has none.
Iterable<Uri> _pathDependencySources(Uri packageRoot) sync* {
  final zon = File.fromUri(packageRoot.resolve('build.zig.zon'));
  if (!zon.existsSync()) return;
  for (final match in RegExp(
    r'\.path\s*=\s*"([^"]+)"',
  ).allMatches(zon.readAsStringSync())) {
    final dir = Directory.fromUri(packageRoot.resolve('${match[1]!}/src'));
    if (!dir.existsSync()) continue;
    for (final entry in dir.listSync(recursive: true)) {
      if (entry is File && entry.path.endsWith('.zig')) yield entry.uri;
    }
  }
}
