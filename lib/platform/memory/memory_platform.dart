import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

abstract class MemoryPlatform {
  static MemoryPlatform create() => switch (Platform.operatingSystem) {
    'android' => AndroidMemoryPlatform(),
    'ohos' => HarmonyRecoveryPlatform(),
    _ => NoopMemoryPlatform(),
  };
  void listen(Future<bool> Function(bool kill) handler);
  void dispose();
  Future<String?> readRecovery();
  Future<void> writeRecovery(String content);
  Future<void> clearRecovery();
}

class NoopMemoryPlatform implements MemoryPlatform {
  @override
  void listen(Future<bool> Function(bool kill) handler) {}
  @override
  void dispose() {}
  @override
  Future<String?> readRecovery() async => null;
  @override
  Future<void> writeRecovery(String content) async {
    throw UnsupportedError('Memory recovery storage is unavailable');
  }

  @override
  Future<void> clearRecovery() async {}
}

class HarmonyRecoveryPlatform extends NoopMemoryPlatform {
  Future<File> _recoveryFile() async {
    final directory = await getTemporaryDirectory();
    return File.fromUri(directory.uri.resolve('trafarch-recovery.json'));
  }

  @override
  Future<String?> readRecovery() async {
    final file = await _recoveryFile();
    try {
      return await file.readAsString();
    } on PathNotFoundException {
      return null;
    }
  }

  @override
  Future<void> writeRecovery(String content) async {
    final file = await _recoveryFile();
    final temporary = await file.parent.createTemp('trafarch-recovery-');
    final staged = File.fromUri(temporary.uri.resolve('checkpoint.json'));
    try {
      await staged.writeAsString(content, flush: true);
      await staged.rename(file.path);
    } finally {
      try {
        if (await staged.exists()) await staged.delete();
        await temporary.delete();
      } on FileSystemException {
        // Cleanup is best effort on a temporary-cache volume.
      }
    }
  }

  @override
  Future<void> clearRecovery() async {
    final file = await _recoveryFile();
    try {
      await file.delete();
    } on PathNotFoundException {
      return;
    }
  }
}

/// Recovery bytes are stored by Android in noBackupFilesDir, never SQLite.
class AndroidMemoryPlatform implements MemoryPlatform {
  static const channel = MethodChannel('transit_card_analyzer/memory');

  @override
  void listen(Future<bool> Function(bool kill) handler) {
    channel.setMethodCallHandler((call) async {
      if (call.method != 'onMemoryPressure') throw MissingPluginException();
      final args = call.arguments;
      if (args is! Map || args['kill'] is! bool) return false;
      final expires = args['expiresAtMillis'];
      if (expires is! int || DateTime.now().millisecondsSinceEpoch >= expires) {
        return false;
      }
      return handler(args['kill'] as bool);
    });
  }

  @override
  void dispose() => channel.setMethodCallHandler(null);
  @override
  Future<String?> readRecovery() =>
      channel.invokeMethod<String>('readRecovery');
  @override
  Future<void> writeRecovery(String content) =>
      channel.invokeMethod<void>('writeRecovery', {'content': content});
  @override
  Future<void> clearRecovery() => channel.invokeMethod<void>('clearRecovery');
}
