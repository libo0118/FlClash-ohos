import 'dart:io';

import 'package:flutter_tools/src/context_runner.dart';
import 'package:flutter_tools/src/globals.dart' as globals;
import 'package:flutter_tools/src/isolated/native_assets/ohos/native_assets.dart';
import 'package:process/process.dart';

// Use the pinned Flutter 3.50.0+ohos-0.0.1-pre tool's locator and native-assets
// resolver, not NDK environment variables alone.
Future<void> main(List<String> args) async {
  if (args.length != 2) {
    throw ArgumentError('Expected the HarmonyOS SDK root and OHOS NDK root.');
  }
  await runInContext(() async {
    final expectedSdk = args[0];
    final expectedNdk = args[1];
    final sdk = globals.harmonySdk;
    if (sdk == null || !sdk.isValidDirectory) {
      throw StateError('Flutter could not locate a valid HarmonyOS SDK.');
    }
    if (!globals.fs.path.equals(sdk.sdkPath, expectedSdk)) {
      throw StateError(
        'Flutter selected ${sdk.sdkPath}, expected $expectedSdk.',
      );
    }
    if (sdk.apiAvailable.isEmpty || sdk.hdcPath == null) {
      throw StateError('Flutter could not resolve the SDK API version or hdc.');
    }

    // Verify required NDK LLVM binaries exist even before native-assets checks.
    final suffix = globals.platform.isWindows ? '.exe' : '';
    final compiler = await cCompilerConfigOhos();
    if (compiler == null) {
      throw StateError(
        'Flutter could not resolve the OHOS native-assets toolchain.',
      );
    }
    final tools = {
      'clang': compiler.compiler,
      'llvm-ar': compiler.archiver,
      'ld.lld': compiler.linker,
    };
    for (final tool in tools.entries) {
      final expected = globals.fs.path.join(
        expectedNdk,
        'native',
        'llvm',
        'bin',
        '${tool.key}$suffix',
      );
      if (!globals.fs.path.equals(tool.value.toFilePath(), expected)) {
        throw StateError('Flutter selected ${tool.value}, expected $expected.');
      }
      if (!File(expected).existsSync()) {
        throw StateError('Missing expected OHOS LLVM tool: $expected');
      }
      stdout.writeln('${tool.key}: ${tool.value}');
    }
    stdout.writeln(
      '${sdk.name}: ${sdk.sdkPath} (${sdk.apiAvailable.join(', ')})',
    );
    stdout.writeln('hdc: ${sdk.hdcPath}');
    stdout.writeln('dart: ${Platform.version}');
  }, overrides: {ProcessManager: () => const LocalProcessManager()});
}
