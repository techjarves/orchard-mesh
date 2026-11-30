import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

Future<void> main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    final config = input.config.code;
    final os = config.targetOS;
    final arch = config.targetArchitecture;
    final source = Directory.fromUri(input.packageRoot.resolve('native/'));
    final buildDir = Directory.fromUri(input.outputDirectory.resolve('cmake/'));
    await buildDir.create(recursive: true);
    final configure = <String>[
      '-S',
      source.path,
      '-B',
      buildDir.path,
      '-DCMAKE_BUILD_TYPE=Release',
    ];
    final isApple = os == OS.iOS || os == OS.macOS;
    String library;
    if (isApple) {
      final sdk = os == OS.iOS ? config.iOS.targetSdk.type : 'macosx';
      final minimum = os == OS.iOS
          ? config.iOS.targetVersion
          : config.macOS.targetVersion;
      configure.addAll([
        '-G',
        'Ninja',
        if (os == OS.iOS) '-DCMAKE_SYSTEM_NAME=iOS',
        '-DCMAKE_OSX_SYSROOT=$sdk',
        '-DCMAKE_OSX_ARCHITECTURES=${arch == Architecture.arm64 ? 'arm64' : 'x86_64'}',
        '-DCMAKE_OSX_DEPLOYMENT_TARGET=$minimum.0',
      ]);
      library = 'liborchard_runtime.dylib';
    } else if (os == OS.android) {
      final abi = switch (arch) {
        Architecture.arm64 => 'arm64-v8a',
        Architecture.arm => 'armeabi-v7a',
        Architecture.x64 => 'x86_64',
        _ => throw UnsupportedError('Android architecture $arch'),
      };
      final ndk = _androidNdk(config);
      configure.addAll([
        '-G',
        'Ninja',
        '-DCMAKE_TOOLCHAIN_FILE=$ndk/build/cmake/android.toolchain.cmake',
        '-DANDROID_ABI=$abi',
        '-DANDROID_PLATFORM=android-${config.android.targetNdkApi}',
        '-DANDROID_STL=c++_static',
      ]);
      library = 'liborchard_runtime.so';
    } else if (os == OS.windows) {
      configure.addAll(['-A', arch == Architecture.arm64 ? 'ARM64' : 'x64']);
      library = 'Release/orchard_runtime.dll';
    } else {
      throw UnsupportedError(
        'Orchard Mesh supports macOS, iOS, Android and Windows.',
      );
    }
    await _run(configure);
    await _run([
      '--build',
      buildDir.path,
      '--target',
      'orchard_runtime',
      '--config',
      'Release',
      '--parallel',
      Platform.numberOfProcessors.clamp(1, 6).toString(),
    ]);
    output.dependencies.addAll(
      source.listSync().whereType<File>().map((file) => file.uri),
    );
    output.assets.code.add(
      CodeAsset(
        package: 'orchard_mesh',
        name: 'runtime.dart',
        linkMode: DynamicLoadingBundled(),
        file: buildDir.uri.resolve(library),
      ),
    );
  });
}

String _androidNdk(CodeConfig config) {
  final compiler = config.cCompiler?.compiler;
  if (compiler != null) {
    var dir = File.fromUri(compiler).parent;
    while (dir.path != dir.parent.path) {
      if (File(
        '${dir.path}/build/cmake/android.toolchain.cmake',
      ).existsSync()) {
        return dir.path;
      }
      dir = dir.parent;
    }
  }
  final env = Platform.environment;
  if (env['ANDROID_NDK_HOME'] case final ndk?) return ndk;
  throw StateError('Install the Android NDK required by Flutter.');
}

Future<void> _run(List<String> args) async {
  final result = await Process.run(
    'cmake',
    args,
    runInShell: Platform.isWindows,
  );
  if (result.exitCode != 0) {
    throw StateError(
      'cmake ${args.join(' ')}\n${result.stdout}\n${result.stderr}',
    );
  }
}
