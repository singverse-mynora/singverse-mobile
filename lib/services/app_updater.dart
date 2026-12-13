import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';

class UpdateFailure implements Exception {
  const UpdateFailure(this.message);
  final String message;
}

class UpdateAsset {
  const UpdateAsset._({
    required this.fileName,
    required this.sizeBytes,
    required this.sha256,
    required this.downloadUrl,
  });

  final String fileName;
  final int sizeBytes;
  final String sha256;
  final Uri downloadUrl;
}

class UpdateRelease {
  const UpdateRelease._({
    required this.version,
    required this.forceUpdate,
    required this.minSupportedVersion,
    required this.changelog,
    required this.asset,
  });

  final String version;
  final bool forceUpdate;
  final String? minSupportedVersion;
  final String changelog;
  final UpdateAsset asset;

  static UpdateRelease? fromResponse(Object? value, Uri baseUri) {
    if (value is! Map<String, dynamic>) {
      throw const UpdateFailure('ShipHub 更新响应格式无效');
    }
    if (value['code'] != 0) {
      throw const UpdateFailure('ShipHub 暂时无法提供更新信息，请重试');
    }
    final data = value['data'];
    if (data is! Map<String, dynamic> || data['has_update'] is! bool) {
      throw const UpdateFailure('ShipHub 更新响应格式无效');
    }
    if (data['has_update'] == false) return null;

    final version = data['latest_version'];
    final forced = data['force_update'];
    final minimum = data['min_supported_version'];
    final changelog = data['changelog'];
    final asset = data['asset'];
    if (version is! String ||
        version.trim().isEmpty ||
        forced is! bool ||
        (minimum != null && minimum is! String) ||
        (changelog != null && changelog is! String) ||
        asset is! Map<String, dynamic>) {
      throw const UpdateFailure('ShipHub 版本信息无效');
    }
    final fileName = asset['file_name'];
    final size = asset['size_bytes'];
    final hash = asset['sha256'];
    final url = asset['download_url'];
    if (fileName is! String ||
        fileName.trim().isEmpty ||
        size is! int ||
        size < 1 ||
        size > 256 * 1024 * 1024 ||
        hash is! String ||
        !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(hash) ||
        url is! String ||
        url.trim().isEmpty) {
      throw const UpdateFailure('ShipHub 安装包信息无效');
    }
    return UpdateRelease._(
      version: version.trim(),
      forceUpdate: forced,
      minSupportedVersion: minimum as String?,
      changelog: (changelog as String?)?.trim() ?? '',
      asset: UpdateAsset._(
        fileName: fileName,
        sizeBytes: size,
        sha256: hash.toLowerCase(),
        downloadUrl: _resolveHttpUrl(baseUri, url),
      ),
    );
  }
}

String shipHubArch(String? preferredAbi) => switch (preferredAbi) {
  'arm64-v8a' => 'arm64',
  'x86' || 'x86_64' => 'x86',
  _ => 'universal',
};

class VerifiedApk {
  const VerifiedApk._(this.file, this.release);
  final File file;
  final UpdateRelease release;

  Future<void> delete() => _deleteDownload(file.parent);
}

class AppUpdater {
  AppUpdater({this.baseUrl = defaultBaseUrl});

  static const defaultBaseUrl = String.fromEnvironment(
    'SHIPHUB_BASE_URL',
    defaultValue: 'https://shiphub.zabox.top',
  );
  static const _timeout = Duration(seconds: 20);
  final String baseUrl;
  HttpClient? _downloadClient;

  Future<UpdateRelease?> check({
    required String currentVersion,
    required String arch,
  }) async {
    final base = _baseUri();
    final url = base
        .resolve('api/v1/apps/singverse-mobile/updates/latest')
        .replace(
          queryParameters: {
            'platform': 'android',
            'arch': arch,
            'channel': 'stable',
            'current_version': currentVersion,
          },
        );
    final client = _client();
    try {
      return await _check(client, url, base).timeout(_timeout);
    } finally {
      client.close(force: true);
    }
  }

  Future<UpdateRelease?> _check(HttpClient client, Uri url, Uri base) async {
    final response = await _get(client, url);
    if (response.statusCode == HttpStatus.notFound) {
      throw const UpdateFailure('ShipHub 未找到更新资源');
    }
    if (response.statusCode != HttpStatus.ok) {
      throw const UpdateFailure('检查更新失败，请稍后重试');
    }
    final body = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (body.length + chunk.length > 256 * 1024) {
        throw const UpdateFailure('ShipHub 更新响应过大');
      }
      body.add(chunk);
    }
    return UpdateRelease.fromResponse(
      jsonDecode(utf8.decode(body.takeBytes())),
      base,
    );
  }

  Future<VerifiedApk> download(
    UpdateRelease release, {
    required Directory cacheDirectory,
    required void Function(double percent) onProgress,
  }) async {
    if (_downloadClient != null) {
      throw const UpdateFailure('已有更新正在下载');
    }
    final client = _client()..autoUncompress = false;
    _downloadClient = client;
    Directory? staging;
    VerifiedApk? verified;
    final asset = release.asset;
    void checkActive() {
      if (_downloadClient != client) {
        throw const UpdateFailure('已取消下载');
      }
    }

    try {
      await cacheDirectory.create(recursive: true);
      staging = await cacheDirectory.createTemp('shiphub-');
      checkActive();
      final response = await _get(client, asset.downloadUrl, apk: true);
      if (response.statusCode != HttpStatus.ok) {
        throw const UpdateFailure('无法下载安装包，请重试');
      }
      final temporary = File('${staging.path}/update.part');
      final output = await temporary.open(mode: FileMode.writeOnly);
      var received = 0;
      // Report whole percent changes to avoid rebuilding the dialog per chunk.
      var reported = 0;
      try {
        await for (final chunk in response.timeout(_timeout)) {
          checkActive();
          received += chunk.length;
          if (received > asset.sizeBytes) {
            throw const UpdateFailure('安装包大小校验失败');
          }
          await output.writeFrom(chunk);
          final percent = received * 100 ~/ asset.sizeBytes;
          if (percent != reported) {
            reported = percent;
            onProgress(percent.toDouble());
          }
        }
      } finally {
        await output.close();
      }
      checkActive();
      if (received != asset.sizeBytes) {
        throw const UpdateFailure('安装包大小校验失败');
      }
      final digest = await sha256.bind(temporary.openRead()).first;
      checkActive();
      if (digest.toString() != asset.sha256) {
        throw const UpdateFailure('安装包 SHA-256 校验失败，请重新下载');
      }
      // The server filename is metadata. Only this fixed name can be installed.
      final apk = await temporary.rename(
        '${staging.path}/singverse-mobile.apk',
      );
      checkActive();
      verified = VerifiedApk._(apk, release);
      return verified;
    } finally {
      if (_downloadClient == client) _downloadClient = null;
      client.close(force: true);
      if (verified == null && staging != null) await _deleteDownload(staging);
    }
  }

  void cancelDownload() {
    final client = _downloadClient;
    _downloadClient = null;
    client?.close(force: true);
  }

  Uri _baseUri() {
    final uri = Uri.tryParse(baseUrl.trim());
    if (uri == null || !_isHttpUrl(uri) || uri.hasQuery) {
      throw const UpdateFailure('ShipHub 服务地址无效');
    }
    return uri.replace(path: '${uri.path.replaceFirst(RegExp(r'/+$'), '')}/');
  }

  static HttpClient _client() => HttpClient()..connectionTimeout = _timeout;

  Future<HttpClientResponse> _get(
    HttpClient client,
    Uri url, {
    bool apk = false,
  }) async {
    for (var redirects = 0; ; redirects++) {
      final request = await client.getUrl(url).timeout(_timeout);
      request.followRedirects = false;
      if (apk) {
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      } else {
        request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      }
      final response = await request.close().timeout(_timeout);
      if (!response.isRedirect) return response;
      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.listen(null).cancel();
      if (redirects == 5 || location == null || location.isEmpty) {
        throw const UpdateFailure('ShipHub 下载地址跳转无效');
      }
      url = _resolveHttpUrl(url, location);
    }
  }
}

bool _isHttpUrl(Uri uri) =>
    (uri.scheme == 'https' || uri.scheme == 'http') &&
    uri.host.isNotEmpty &&
    uri.userInfo.isEmpty &&
    !uri.hasFragment &&
    uri.port > 0 &&
    uri.port <= 65535;

Uri _resolveHttpUrl(Uri from, String location) {
  final relative = Uri.tryParse(location);
  final url = relative == null ? null : from.resolveUri(relative);
  if (url == null ||
      !_isHttpUrl(url) ||
      (from.scheme == 'https' && url.scheme != 'https')) {
    throw const UpdateFailure('ShipHub 下载地址无效');
  }
  return url;
}

Future<void> _deleteDownload(Directory directory) async {
  try {
    await directory.delete(recursive: true);
  } on PathNotFoundException {
    // Android may have cleared the cache already.
  }
}
