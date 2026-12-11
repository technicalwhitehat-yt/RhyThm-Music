import 'dart:io';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:permission_handler/permission_handler.dart';
import '/native_bindings/andrid_utils.dart' show SDKInt;

class PermissionService {
  static const MethodChannel _systemChannel =
      MethodChannel('com.twh.rhythm_music/system_utils');

  static int _getSdkInt() {
    try {
      return SDKInt.Companion.getSDKInt();
    } catch (_) {
      return 33; // Default to modern Android if JNI binding fails
    }
  }

  static Future<bool> isBatteryOptimizationIgnored() async {
    if (!GetPlatform.isAndroid) return true;
    try {
      return await Permission.ignoreBatteryOptimizations.isGranted;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> requestIgnoreBatteryOptimizations() async {
    if (!GetPlatform.isAndroid) return true;
    try {
      final isGranted = await Permission.ignoreBatteryOptimizations.isGranted;
      if (!isGranted) {
        final status = await Permission.ignoreBatteryOptimizations.request();
        return status.isGranted;
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Opens Android's Battery Optimization settings page directly.
  static Future<bool> openBatteryOptimizationSettings() async {
    if (!GetPlatform.isAndroid) return true;
    try {
      final res = await _systemChannel.invokeMethod<bool>(
        'openBatteryOptimizationSettings',
      );
      return res ?? false;
    } catch (_) {
      try {
        return await openAppSettings();
      } catch (_) {
        return false;
      }
    }
  }

  /// Requests battery optimization exemption via OS prompt, and if not granted
  /// (e.g. OEM restriction), navigates directly to Battery Optimization Settings.
  static Future<bool> requestOrOpenBatteryOptimizationSettings() async {
    if (!GetPlatform.isAndroid) return true;
    final granted = await requestIgnoreBatteryOptimizations();
    if (granted) return true;
    await openBatteryOptimizationSettings();
    return await isBatteryOptimizationIgnored();
  }

  /// Returns free disk bytes available at [path], or null if unavailable.
  static Future<int?> getAvailableStorageBytes(String path) async {
    if (!GetPlatform.isAndroid) return null;
    try {
      final bytes = await _systemChannel.invokeMethod<int>(
        'getAvailableStorageBytes',
        {'path': path},
      );
      return bytes;
    } catch (_) {
      return null;
    }
  }

  static Future<bool> isStoragePermissionGranted() async {
    if (GetPlatform.isDesktop) {
      return true;
    }
    // Direct write test on external folder first
    try {
      final testDir = Directory("/storage/emulated/0/RhyThm Music");
      if (!await testDir.exists()) await testDir.create(recursive: true);
      final testFile = File("/storage/emulated/0/RhyThm Music/.perm_test");
      await testFile.writeAsString("ok");
      await testFile.delete();
      return true;
    } catch (_) {}

    try {
      if (await Permission.manageExternalStorage.isGranted) return true;
      if (await Permission.storage.isGranted) return true;
    } catch (_) {}

    final sdk = _getSdkInt();
    if (sdk < 30) {
      return (await Permission.storage.status).isGranted;
    } else {
      return await Permission.manageExternalStorage.isGranted;
    }
  }

  static Future<bool> getExtStoragePermission() async {
    if (GetPlatform.isDesktop) {
      return true;
    }

    // First check if direct access already works
    if (await isStoragePermissionGranted()) {
      return true;
    }

    final sdk = _getSdkInt();
    if (sdk < 30) {
      var status = await Permission.storage.status;
      if (status.isDenied) {
        await [
          Permission.storage,
          Permission.accessMediaLocation,
          Permission.mediaLibrary,
        ].request();
      }

      if (await isStoragePermissionGranted() || (await Permission.storage.status).isGranted) {
        return true;
      }

      if (await Permission.storage.isPermanentlyDenied) {
        await openAppSettings();
      }

      return await isStoragePermissionGranted() || (await Permission.storage.status).isGranted;
    } else {
      if (!await Permission.manageExternalStorage.isGranted) {
        await Permission.manageExternalStorage.request();
        if (await isStoragePermissionGranted() || await Permission.manageExternalStorage.isGranted) {
          return true;
        }

        // Also request standard storage/audio permissions as fallback
        await [
          Permission.storage,
          Permission.audio,
        ].request();

        if (await isStoragePermissionGranted()) {
          return true;
        }

        if (await Permission.manageExternalStorage.isPermanentlyDenied) {
          await openAppSettings();
        }

        return await isStoragePermissionGranted() || await Permission.manageExternalStorage.isGranted;
      }
      return true;
    }
  }
}
