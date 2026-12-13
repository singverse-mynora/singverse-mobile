import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:singverse_mobile/core/app_updates.dart';
import 'package:singverse_mobile/services/app_updater.dart';

Map<String, Object?> _shipHubReply({
  bool force = false,
  String downloadUrl = '/download',
  int size = 8,
  String? digest,
}) => {
  'code': 0,
  'message': 'ok',
  'data': {
    'has_update': true,
    'force_update': force,
    'min_supported_version': '1.0.0',
    'latest_version': '2.0.0',
    'changelog': '更新曲库\n改进录音',
    'asset': {
      'file_name': 'singverse-mobile.apk',
      'size_bytes': size,
      'sha256': digest ?? 'a' * 64,
      'download_url': downloadUrl,
    },
  },
};

String _origin(HttpServer server) => 'http://127.0.0.1:${server.port}';

Future<HttpServer> _serve(
  FutureOr<void> Function(HttpRequest request) handle,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handle);
  return server;
}

Future<Directory> _cache() async {
  final cache = await Directory.systemTemp.createTemp(
    'singverse-updater-test-',
  );
  addTearDown(() => cache.delete(recursive: true));
  return cache;
}

class _TestPlatform implements UpdatePlatform {
  _TestPlatform(this.cache);
  final Directory cache;
  int installCalls = 0;

  @override
  Future<UpdateDevice> info() async =>
      (version: '1.0.0', arch: 'x86', cacheDirectory: cache);

  @override
  Future<InstallOutcome> install(VerifiedApk apk) async {
    installCalls++;
    return InstallOutcome.installer;
  }
}

void main() {
  final base = Uri.parse('https://shiphub.example/');

  group('ShipHub response', () {
    test('parses release and asset metadata', () {
      final result = UpdateRelease.fromResponse(_shipHubReply(), base)!;
      expect(result.version, '2.0.0');
      expect(result.minSupportedVersion, '1.0.0');
      expect(result.changelog, '更新曲库\n改进录音');
      expect(result.forceUpdate, isFalse);
      expect(result.asset.fileName, 'singverse-mobile.apk');
      expect(result.asset.sizeBytes, 8);
      expect(result.asset.sha256, 'a' * 64);
      expect(result.asset.downloadUrl, base.resolve('/download'));
    });

    test('uses the server force flag and accepts an uppercase digest', () {
      final result = UpdateRelease.fromResponse(
        _shipHubReply(force: true, digest: 'AB' * 32),
        base,
      )!;
      expect(result.forceUpdate, isTrue);
      expect(result.asset.sha256, 'ab' * 32);
    });

    test('has_update=false needs no asset and produces no prompt', () {
      expect(
        UpdateRelease.fromResponse({
          'code': 0,
          'message': 'ok',
          'data': {'has_update': false, 'force_update': true, 'asset': null},
        }, base),
        isNull,
      );
    });

    test('rejects failed or malformed replies and insecure HTTPS URLs', () {
      for (final reply in [
        {'code': 1, 'message': 'not found'},
        {'code': 0, 'data': <String, Object?>{}},
        _shipHubReply(digest: ''),
        _shipHubReply(downloadUrl: 'http://shiphub.example/download'),
      ]) {
        expect(
          () => UpdateRelease.fromResponse(reply, base),
          throwsA(isA<UpdateFailure>()),
        );
      }
    });

    test('maps Android ABIs to the ShipHub names', () {
      expect(shipHubArch('arm64-v8a'), 'arm64');
      expect(shipHubArch('x86_64'), 'x86');
      expect(shipHubArch('x86'), 'x86');
      expect(shipHubArch('armeabi-v7a'), 'universal');
      expect(shipHubArch(null), 'universal');
    });
  });

  test(
    'checks stable and streams a 302 download before verifying the APK',
    () async {
      final bytes = List<int>.generate(4096, (index) => index % 256);
      final continueDownload = Completer<void>();
      Uri? checkUri;
      String? ossQuery;
      final oss = await _serve((request) async {
        ossQuery = request.uri.query;
        request.response.bufferOutput = false;
        request.response.add(bytes.sublist(0, bytes.length ~/ 2));
        await request.response.flush();
        await continueDownload.future;
        request.response.add(bytes.sublist(bytes.length ~/ 2));
        await request.response.close();
      });
      final hub = await _serve((request) async {
        if (request.uri.path == '/download') {
          await request.response.redirect(
            Uri.parse('${_origin(oss)}/update.apk?signature=mock%2Bkey'),
          );
          return;
        }
        checkUri = request.uri;
        request.response.write(
          jsonEncode(
            _shipHubReply(
              size: bytes.length,
              digest: sha256.convert(bytes).toString().toUpperCase(),
            ),
          ),
        );
        await request.response.close();
      });
      final updater = AppUpdater(baseUrl: '${_origin(hub)}/');
      final result = (await updater.check(
        currentVersion: '1.0.0+42',
        arch: 'arm64',
      ))!;
      expect(checkUri?.path, '/api/v1/apps/singverse-mobile/updates/latest');
      expect(checkUri?.queryParameters, {
        'platform': 'android',
        'arch': 'arm64',
        'channel': 'stable',
        'current_version': '1.0.0+42',
      });

      final cache = await _cache();
      final progress = <double>[];
      final apk = await updater.download(
        result,
        cacheDirectory: cache,
        onProgress: (percent) {
          progress.add(percent);
          if (percent == 50 && !continueDownload.isCompleted) {
            continueDownload.complete();
          }
        },
      );
      expect(ossQuery, 'signature=mock%2Bkey');
      expect(progress, containsAllInOrder([50, 100]));
      expect(await apk.file.readAsBytes(), bytes);
      expect(await apk.file.parent.list().length, 1);
      await apk.delete();
      expect(await cache.list().isEmpty, isTrue);
    },
  );

  test(
    'a wrong SHA-256 removes the download and never invokes install',
    () async {
      final bytes = utf8.encode('test-apk');
      final hub = await _serve((request) async {
        if (request.uri.path == '/download') {
          request.response.add(bytes);
        } else {
          request.response.write(jsonEncode(_shipHubReply(size: bytes.length)));
        }
        await request.response.close();
      });
      final cache = await _cache();
      final platform = _TestPlatform(cache);
      SharedPreferences.setMockInitialValues({});
      final updates = AppUpdates(
        preferences: await SharedPreferences.getInstance(),
        updater: AppUpdater(baseUrl: _origin(hub)),
        platform: platform,
      );
      addTearDown(updates.dispose);

      await updates.check(manual: true);
      await updates.downloadAndInstall(updates.release!);
      expect(updates.installStatus, contains('SHA-256 校验失败'));
      expect(updates.ready, isFalse);
      expect(platform.installCalls, 0);
      expect(await cache.list().isEmpty, isTrue);
    },
  );
}
