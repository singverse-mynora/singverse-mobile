import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/app_updates.dart';
import '../../services/app_updater.dart';

Future<void> showUpdateDialog(
  BuildContext context,
  AppUpdates updates,
  UpdateRelease release,
) => showDialog<void>(
  context: context,
  routeSettings: const RouteSettings(name: 'updates-dialog'),
  barrierDismissible: false,
  builder: (_) => _UpdateDialog(updates: updates, release: release),
);

class _UpdateDialog extends StatelessWidget {
  const _UpdateDialog({required this.updates, required this.release});

  final AppUpdates updates;
  final UpdateRelease release;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: updates,
    builder: (context, _) {
      final canDismiss = !release.forceUpdate && !updates.busy;
      return PopScope<void>(
        canPop: canDismiss,
        child: AlertDialog(
          scrollable: true,
          title: Text(
            release.forceUpdate
                ? '需要更新至 ${release.version}'
                : '发现新版本 ${release.version}',
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(release.changelog.isEmpty ? '暂无更新说明' : release.changelog),
              if (updates.downloading) ...[
                const SizedBox(height: 16),
                LinearProgressIndicator(
                  value: updates.downloadPercent / 100,
                  semanticsLabel: '下载进度',
                ),
                const SizedBox(height: 8),
                Text(
                  updates.downloadPercent == 100
                      ? '下载完成，正在校验安装包…'
                      : '正在下载 ${updates.downloadPercent.toStringAsFixed(0)}%',
                ),
              ],
              if (updates.installStatus case final status?) ...[
                const SizedBox(height: 12),
                Semantics(liveRegion: true, child: Text(status)),
              ],
              if (canDismiss)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton(
                    onPressed: () {
                      unawaited(
                        updates.skip(release).catchError((Object _) {}),
                      );
                      Navigator.of(context).pop();
                    },
                    child: const Text('跳过此版本'),
                  ),
                ),
            ],
          ),
          actions: [
            if (!release.forceUpdate)
              TextButton(
                onPressed: canDismiss
                    ? () => Navigator.of(context).pop()
                    : null,
                child: const Text('稍后'),
              ),
            if (updates.downloading)
              TextButton(
                onPressed: updates.cancelDownload,
                child: const Text('取消下载'),
              )
            else
              FilledButton(
                onPressed: updates.busy
                    ? null
                    : () => updates.downloadAndInstall(release),
                child: Text(updates.ready ? '安装更新' : '下载并安装'),
              ),
          ],
        ),
      );
    },
  );
}
