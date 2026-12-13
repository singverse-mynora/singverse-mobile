import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/app_updater.dart';

typedef UpdateDevice = ({
  String version,
  String arch,
  Directory cacheDirectory,
});

enum InstallOutcome { installer, permissionDenied, deferred }

abstract interface class UpdatePlatform {
  Future<UpdateDevice> info();
  Future<InstallOutcome> install(VerifiedApk apk);
}

class NativeUpdatePlatform implements UpdatePlatform {
  static const channel = MethodChannel('singverse/updates');

  @override
  Future<UpdateDevice> info() async {
    final data = await channel.invokeMapMethod<String, Object?>('info');
    final version = data?['version'];
    final cachePath = data?['cacheDirectory'];
    if (version is! String || version.isEmpty || cachePath is! String) {
      throw const UpdateFailure('无法读取当前应用版本');
    }
    return (
      version: version,
      arch: shipHubArch(data?['abi'] as String?),
      cacheDirectory: Directory(cachePath),
    );
  }

  @override
  Future<InstallOutcome> install(VerifiedApk apk) async =>
      switch (await channel.invokeMethod<String>('install', {
        'path': apk.file.path,
        'version': apk.release.version,
        'size': apk.release.asset.sizeBytes,
        'sha256': apk.release.asset.sha256,
      })) {
        'installer' => InstallOutcome.installer,
        'permission-denied' => InstallOutcome.permissionDenied,
        'deferred' => InstallOutcome.deferred,
        _ => throw const UpdateFailure('无法打开系统安装程序，请重试'),
      };
}

class AppUpdates extends ChangeNotifier {
  AppUpdates({
    required this.preferences,
    this.enabled = true,
    AppUpdater? updater,
    UpdatePlatform? platform,
  }) : _updater = updater ?? AppUpdater(),
       _platform = platform ?? NativeUpdatePlatform();

  final SharedPreferences preferences;
  final bool enabled;
  final AppUpdater _updater;
  final UpdatePlatform _platform;
  UpdateDevice? _device;
  VerifiedApk? _apk;
  UpdateRelease? release;
  String? checkStatus, installStatus;
  double downloadPercent = 0;
  bool checking = false, downloading = false, installing = false;
  bool _disposed = false, _startupChecked = false, _promptPending = false;
  bool _downloadCancelled = false;

  String? get currentVersion => _device?.version;
  bool get busy => checking || downloading || installing;
  bool get ready => _apk != null;
  bool get promptPending => _promptPending;
  String get _skipKey => 'shiphub-skip:${_updater.baseUrl}';

  Future<void> checkOnStartup() async {
    if (_startupChecked) return;
    _startupChecked = true;
    await check();
  }

  Future<void> check({bool manual = false}) async {
    if (!enabled || _disposed || busy) return;
    checking = true;
    if (manual) checkStatus = '正在检查更新…';
    notifyListeners();
    try {
      if (_device == null) {
        _device = await _platform.info();
        if (_disposed) return;
        notifyListeners();
      }
      final device = _device!;
      final candidate = await _updater.check(
        currentVersion: device.version,
        arch: device.arch,
      );
      if (_disposed) return;
      if (release?.version != candidate?.version ||
          release?.asset.sha256 != candidate?.asset.sha256 ||
          release?.asset.sizeBytes != candidate?.asset.sizeBytes) {
        _discardApk();
        installStatus = null;
      }
      release = candidate;
      _promptPending =
          candidate != null &&
          (manual ||
              candidate.forceUpdate ||
              preferences.getString(_skipKey) != candidate.version);
      checkStatus = candidate != null
          ? '发现新版本 ${candidate.version}'
          : manual
          ? '已是最新版本'
          : null;
    } catch (error) {
      if (!_disposed && manual) {
        checkStatus = _message(error, '检查更新失败，请检查网络后重试');
      }
    } finally {
      checking = false;
      if (!_disposed) notifyListeners();
    }
  }

  void consumePrompt() => _promptPending = false;

  Future<void> skip(UpdateRelease candidate) async {
    if (candidate.forceUpdate || release != candidate || busy) return;
    _discardApk();
    installStatus = null;
    await preferences.setString(_skipKey, candidate.version);
  }

  Future<void> downloadAndInstall(UpdateRelease candidate) async {
    if (!enabled || _disposed || busy || candidate != release) return;
    if (_apk == null) {
      final device = _device;
      if (device == null) return;
      _downloadCancelled = false;
      downloading = true;
      downloadPercent = 0;
      installStatus = null;
      notifyListeners();
      try {
        final apk = await _updater.download(
          candidate,
          cacheDirectory: device.cacheDirectory,
          onProgress: (percent) {
            if (_disposed || _downloadCancelled) return;
            downloadPercent = percent;
            notifyListeners();
          },
        );
        if (_disposed || _downloadCancelled) {
          unawaited(apk.delete().catchError((Object _) {}));
          return;
        }
        _apk = apk;
      } catch (error) {
        installStatus = _downloadCancelled
            ? '已取消下载，可重新下载'
            : _message(error, '下载失败，请检查网络或存储空间后重试');
      } finally {
        downloading = false;
        if (!_disposed) notifyListeners();
      }
    }
    final apk = _apk;
    if (apk == null || _disposed || busy) return;
    installing = true;
    installStatus = '正在准备系统安装…';
    notifyListeners();
    try {
      installStatus = switch (await _platform.install(apk)) {
        InstallOutcome.installer => '请在系统安装页面确认更新',
        InstallOutcome.deferred => '请先结束录音、混音或导出，再点击安装',
        InstallOutcome.permissionDenied => '请允许安装此来源的应用，再点击安装',
      };
    } catch (error) {
      if (error is PlatformException && error.code == 'invalid-apk') {
        _discardApk();
      }
      installStatus = _message(error, '无法打开系统安装程序，请重试');
    } finally {
      installing = false;
      if (!_disposed) notifyListeners();
    }
  }

  void cancelDownload() {
    if (!downloading) return;
    _downloadCancelled = true;
    _updater.cancelDownload();
    installStatus = '正在取消下载…';
    notifyListeners();
  }

  String _message(Object error, String fallback) => switch (error) {
    UpdateFailure(:final message) => message,
    PlatformException(:final message) => message ?? fallback,
    _ => fallback,
  };

  void _discardApk() {
    final apk = _apk;
    _apk = null;
    if (apk != null) unawaited(apk.delete().catchError((Object _) {}));
  }

  @override
  void dispose() {
    _disposed = true;
    _updater.cancelDownload();
    // Leave any granted content URI usable by the Android installer. Android
    // can evict cached files, and the native bridge prunes old downloads.
    super.dispose();
  }
}
