import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:singverse_mobile/core/app_updates.dart';
import 'package:singverse_mobile/features/updates/update_dialog.dart';
import 'package:singverse_mobile/services/app_updater.dart';

const _base = 'http://localhost:18123';
const _version = '2.0.0';
const _changelog = '修复录音回放';

class _Updater extends AppUpdater {
  _Updater({this.forced, this.offline = false}) : super(baseUrl: _base);
  final bool? forced;
  bool offline;
  int checks = 0;

  @override
  Future<UpdateRelease?> check({
    required String currentVersion,
    required String arch,
  }) async {
    checks++;
    if (offline) throw const SocketException('test offline');
    if (forced == null) return null;
    return UpdateRelease.fromResponse({
      'code': 0,
      'message': 'ok',
      'data': {
        'has_update': true,
        'force_update': forced,
        'latest_version': _version,
        'changelog': _changelog,
        'asset': {
          'file_name': 'release.apk',
          'size_bytes': 8,
          'sha256': 'a' * 64,
          'download_url': '/download',
        },
      },
    }, Uri.parse(_base));
  }
}

class _Platform implements UpdatePlatform {
  @override
  Future<UpdateDevice> info() async =>
      (version: '1.0.0', arch: 'arm64', cacheDirectory: Directory.systemTemp);

  @override
  Future<InstallOutcome> install(VerifiedApk apk) =>
      throw StateError('Unexpected install');
}

Future<AppUpdates> _updates(_Updater updater, {bool skipped = false}) async {
  SharedPreferences.setMockInitialValues({
    if (skipped) 'shiphub-skip:$_base': _version,
  });
  final updates = AppUpdates(
    updater: updater,
    preferences: await SharedPreferences.getInstance(),
    platform: _Platform(),
  );
  addTearDown(updates.dispose);
  return updates;
}

Future<void> _openDialog(
  WidgetTester tester,
  AppUpdates updates, {
  bool darkAndLarge = false,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: darkAndLarge ? ThemeData.dark() : ThemeData.light(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(darkAndLarge ? 2 : 1),
          disableAnimations: darkAndLarge,
        ),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () =>
                showUpdateDialog(context, updates, updates.release!),
            child: const Text('打开'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开'));
  await tester.pumpAndSettle();
}

void main() {
  test('startup checks once and stays silent when offline', () async {
    final updater = _Updater(offline: true);
    final updates = await _updates(updater);
    await updates.checkOnStartup();
    await updates.checkOnStartup();
    expect(updater.checks, 1);
    expect(updates.currentVersion, '1.0.0');
    expect(updates.checkStatus, isNull);
    expect(updates.promptPending, isFalse);

    await updates.check(manual: true);
    expect(updates.checkStatus, contains('检查网络'));
    updater.offline = false;
    await updates.check(manual: true);
    expect(updates.checkStatus, '已是最新版本');
  });

  test('manual check can show a previously skipped optional release', () async {
    final updates = await _updates(_Updater(forced: false), skipped: true);
    await updates.checkOnStartup();
    expect(updates.promptPending, isFalse);
    await updates.check(manual: true);
    expect(updates.promptPending, isTrue);
  });

  testWidgets(
    'forced release overrides skip and blocks back and barrier taps',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(375, 680);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final updates = await _updates(_Updater(forced: true), skipped: true);
      await updates.checkOnStartup();
      expect(updates.promptPending, isTrue);
      await _openDialog(tester, updates);
      expect(find.text('需要更新至 $_version'), findsOneWidget);
      expect(find.text(_changelog), findsOneWidget);
      expect(find.text('稍后'), findsNothing);
      expect(find.text('跳过此版本'), findsNothing);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('下载并安装').hitTestable(), findsOneWidget);
    },
  );

  testWidgets('optional dialog can go back in landscape with large text', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(680, 375);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final updates = await _updates(_Updater(forced: false));
    await updates.checkOnStartup();
    await _openDialog(tester, updates, darkAndLarge: true);
    expect(find.text('发现新版本 $_version'), findsOneWidget);
    expect(find.text('稍后').hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });
}
