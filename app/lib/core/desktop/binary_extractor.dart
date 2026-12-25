import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:fensy/core/app_logger.dart';
import 'package:fensy/core/app_paths.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

abstract final class BinaryExtractor {
  /// The core binary is branded fensyCore and ships beside Fensy.exe in
  /// desktop installs; the asset copy under data/flutter_assets is the
  /// fallback that gets extracted to the data dir when the sibling is
  /// missing.
  static const _coreExeName = 'fensyCore.exe';
  static const _coreUnixName = 'fensyCore';
  static const _quicExeName = 'fensyQuic.exe';
  static const _quicUnixName = 'fensyQuic';
  static const _quicAndroidLib = 'libfensy_quic.so';

  static Future<String> _assetNameForDevice() async {
    if (Platform.isWindows) return _coreExeName;
    if (Platform.isMacOS || Platform.isLinux) return _coreUnixName;

    try {
      final android = await DeviceInfoPlugin().androidInfo;
      final abis = android.supportedAbis;
      AppLogger.info('FenzyCoreService', 'Android ABIs: ${abis.join(", ")}');
      if (abis.contains('arm64-v8a')) return 'libconcord.so';
      if (abis.contains('armeabi-v7a')) return 'libconcord.so';
      if (abis.contains('x86_64')) return 'libconcord.so';
    } catch (e) {
      AppLogger.warn('FenzyCoreService', 'Failed to inspect ABI: $e');
    }
    return 'libconcord.so';
  }

  static Future<String> extractMihomoBinary() async {
    if (Platform.isAndroid) {
      try {
        const channel = MethodChannel('me.fensy.app/native');
        final libDir = await channel.invokeMethod<String>('getNativeLibraryDir');
        if (libDir != null) {
          final libFile = File(p.join(libDir, 'libconcord.so'));
          if (await libFile.exists()) {
            AppLogger.info('FenzyCoreService', 'Using native Concord library at: ${libFile.path}');
            return libFile.path;
          }
        }
      } catch (e) {
        AppLogger.warn('FenzyCoreService', 'Native library check bypassed: $e');
      }
      return 'libconcord.so';
    }

    // Desktop: prefer the fensyCore.exe shipped next to Fensy.exe, so the
    // visible install layout has the branded binary at the top level.
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      final exeDir = File(Platform.resolvedExecutable).parent;
      final sibling = File(p.join(
        exeDir.path,
        Platform.isWindows ? _coreExeName : _coreUnixName,
      ));
      if (await sibling.exists() && await sibling.length() > 0) {
        await _makeExecutable(sibling);
        AppLogger.info('FenzyCoreService', 'Using sibling core binary at: ${sibling.path}');
        return sibling.path;
      }
    }

    final assetName = await _assetNameForDevice();
    final binDir = Directory(await AppPaths.binDir);
    if (!await binDir.exists()) {
      await binDir.create(recursive: true);
    }

    final executableName = Platform.isWindows ? _coreExeName : _coreUnixName;
    final targetFile = File(p.join(binDir.path, executableName));

    ByteData? byteData;
    try {
      byteData = await rootBundle.load('assets/bin/$assetName');
    } catch (_) {
      final diskAsset = File(p.join('assets', 'bin', assetName));
      if (diskAsset.existsSync()) {
        final bytes = diskAsset.readAsBytesSync();
        byteData = ByteData.view(bytes.buffer);
      } else {
        final projectAsset =
            File(p.join(Directory.current.path, 'assets', 'bin', assetName));
        if (projectAsset.existsSync()) {
          final bytes = projectAsset.readAsBytesSync();
          byteData = ByteData.view(bytes.buffer);
        }
      }
    }

    if (byteData == null) {
      if (await targetFile.exists() && await targetFile.length() > 0) {
        await _makeExecutable(targetFile);
        return targetFile.path;
      }
      throw StateError('Concord core binary asset not found: assets/bin/$assetName');
    }

    final assetBytes = byteData.buffer.asUint8List(
      byteData.offsetInBytes,
      byteData.lengthInBytes,
    );
    final assetLength = assetBytes.length;

    if (await targetFile.exists()) {
      final currentLength = await targetFile.length();
      if (currentLength == assetLength) {
        final currentBytes = await targetFile.readAsBytes();
        final currentHash = sha256.convert(currentBytes).toString();
        final expectedHash = sha256.convert(assetBytes).toString();
        if (currentHash == expectedHash) {
          await _makeExecutable(targetFile);
          return targetFile.path;
        }
        AppLogger.warn(
          'FenzyCoreService',
          'Binary integrity hash mismatch on disk. Re-extracting verified asset...',
        );
      } else {
        AppLogger.info(
          'FenzyCoreService',
          'Stale binary on disk ($currentLength bytes vs expected $assetLength bytes). Re-extracting...',
        );
      }
    }

    AppLogger.info('FenzyCoreService', 'Extracting $assetName ($assetLength bytes) -> ${targetFile.path}');
    await targetFile.writeAsBytes(assetBytes, flush: true);
    await _makeExecutable(targetFile);

    if (!await targetFile.exists() || await targetFile.length() == 0) {
      throw StateError('Failed to extract $assetName to ${targetFile.path}');
    }
    return targetFile.path;
  }

  /// Extracts or resolves the QUIC live-presence helper binary.
  static Future<String> extractQuicClientBinary() async {
    if (Platform.isAndroid) {
      try {
        const channel = MethodChannel('me.fensy.app/native');
        final libDir = await channel.invokeMethod<String>('getNativeLibraryDir');
        if (libDir != null) {
          final libFile = File(p.join(libDir, _quicAndroidLib));
          if (await libFile.exists()) {
            AppLogger.info(
              'QuicPresence',
              'Using native QUIC helper at: ${libFile.path}',
            );
            return libFile.path;
          }
        }
      } catch (e) {
        AppLogger.warn('QuicPresence', 'Native library lookup failed: $e');
      }
      throw StateError('Android QUIC helper $_quicAndroidLib not found');
    }

    final executableName =
        Platform.isWindows ? _quicExeName : _quicUnixName;
    final exeDir = File(Platform.resolvedExecutable).parent;
    final sibling = File(p.join(exeDir.path, executableName));
    if (await sibling.exists() && await sibling.length() > 0) {
      await _makeExecutable(sibling);
      return sibling.path;
    }

    final binDir = Directory(await AppPaths.binDir);
    if (!await binDir.exists()) {
      await binDir.create(recursive: true);
    }
    final targetFile = File(p.join(binDir.path, executableName));

    ByteData? byteData;
    try {
      byteData = await rootBundle.load('assets/bin/$executableName');
    } catch (_) {
      final diskAsset = File(p.join('assets', 'bin', executableName));
      if (diskAsset.existsSync()) {
        final bytes = diskAsset.readAsBytesSync();
        byteData = ByteData.view(bytes.buffer);
      } else {
        final projectAsset = File(
          p.join(Directory.current.path, 'assets', 'bin', executableName),
        );
        if (projectAsset.existsSync()) {
          final bytes = projectAsset.readAsBytesSync();
          byteData = ByteData.view(bytes.buffer);
        }
      }
    }

    if (byteData == null) {
      if (await targetFile.exists() && await targetFile.length() > 0) {
        await _makeExecutable(targetFile);
        return targetFile.path;
      }
      throw StateError('QUIC helper asset not found: assets/bin/$executableName');
    }

    final assetBytes = byteData.buffer.asUint8List(
      byteData.offsetInBytes,
      byteData.lengthInBytes,
    );
    if (await targetFile.exists() &&
        await targetFile.length() == assetBytes.length) {
      final currentHash = sha256.convert(await targetFile.readAsBytes()).toString();
      final expectedHash = sha256.convert(assetBytes).toString();
      if (currentHash == expectedHash) {
        await _makeExecutable(targetFile);
        return targetFile.path;
      }
    }

    await targetFile.writeAsBytes(assetBytes, flush: true);
    await _makeExecutable(targetFile);
    return targetFile.path;
  }

  static Future<void> _makeExecutable(File file) async {
    if (Platform.isWindows) return;
    try {
      await Process.run('chmod', ['755', file.path]);
    } catch (e) {
      AppLogger.warn('FenzyCoreService', 'chmod on ${file.path} failed: $e');
    }
  }
}
