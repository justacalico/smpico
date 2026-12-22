import 'package:flutter/material.dart';

import '../core/updater.dart';
import '../i18n.dart';
import '../theme.dart';
import 'common.dart';

class UpdateDialog extends StatefulWidget {
  const UpdateDialog({super.key});

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Updater.instance,
      builder: (context, _) {
        final updater = Updater.instance;
        final info = updater.available;
        final version = info?.version ?? '';
        final title = switch (updater.stage) {
          UpdateStage.ready => t.updateReady,
          UpdateStage.downloading => t.downloadingUpdate,
          UpdateStage.installing => t.installingUpdate,
          UpdateStage.error => t.updateFailed,
          _ => t.smpicoIsAvailable(arg1: version),
        };
        return Dialog(
          backgroundColor: EZColors.panel,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Image.asset(
                        'assets/icons/smpico.png',
                        width: 24,
                        height: 24,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          title,
                          style: const TextStyle(
                            color: EZColors.textBright,
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  _body(updater, info),
                  const SizedBox(height: 18),
                  _buttons(updater, info),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _body(Updater updater, UpdateInfo? info) {
    switch (updater.stage) {
      case UpdateStage.downloading:
        final percent = (updater.downloadProgress * 100).round();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            LinearProgressIndicator(
              value: updater.downloadProgress == 0
                  ? null
                  : updater.downloadProgress,
              color: EZColors.accent,
              backgroundColor: EZColors.button,
              minHeight: 6,
              borderRadius: BorderRadius.circular(3),
            ),
            const SizedBox(height: 10),
            Text(
              t.updateDownloadProgress(arg1: '$percent'),
              style: const TextStyle(color: EZColors.text, fontSize: 13),
            ),
          ],
        );
      case UpdateStage.ready:
        return Text(
          t.updateReadyBody,
          style: const TextStyle(
            color: EZColors.text,
            fontSize: 13,
            height: 1.4,
          ),
        );
      case UpdateStage.installing:
        return Row(
          children: [
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                t.updateInstallingBody,
                style: const TextStyle(color: EZColors.text, fontSize: 13),
              ),
            ),
          ],
        );
      case UpdateStage.error:
        final detail = switch (updater.errorKey) {
          'packageUnavailable' => t.updateNoAsset,
          'installFolderNotWritable' => t.updateAutomaticUnavailable,
          'checksumMismatch' => t.updateChecksumMismatch,
          'androidInstallPermission' => t.androidInstallPermissionNeeded,
          _ => updater.error ?? '',
        };
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              detail,
              style: const TextStyle(
                color: EZColors.text,
                fontSize: 13,
                height: 1.4,
              ),
              maxLines: 5,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        );
      default:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              t.updateAvailableBody,
              style: const TextStyle(
                color: EZColors.text,
                fontSize: 13,
                height: 1.4,
              ),
            ),
            if (info != null && !info.canDownload) ...[
              const SizedBox(height: 8),
              Text(
                t.updateNoAsset,
                style: const TextStyle(color: EZColors.warn, fontSize: 12),
              ),
            ],
          ],
        );
    }
  }

  Widget _buttons(Updater updater, UpdateInfo? info) {
    final close = EZButton(
      updater.stage == UpdateStage.error ? t.close : t.later,
      height: 32,
      onPressed: _busy ? null : () => Navigator.of(context).pop(),
    );
    switch (updater.stage) {
      case UpdateStage.downloading:
      case UpdateStage.installing:
        return Row(children: [const Spacer(), close]);
      case UpdateStage.ready:
        return Row(
          children: [
            const Spacer(),
            close,
            const SizedBox(width: 8),
            EZButton(
              t.installUpdate,
              height: 32,
              color: EZColors.accent,
              textColor: const Color(0xFF111111),
              onPressed: _busy
                  ? null
                  : () => _run(updater.installPreparedUpdate),
            ),
          ],
        );
      case UpdateStage.error:
        return Row(
          children: [
            if ((info?.releaseUrl ?? '').isNotEmpty)
              EZButton(
                t.viewRelease,
                height: 32,
                onPressed: () => openExternalUrl(context, info!.releaseUrl),
              ),
            const Spacer(),
            close,
            if (info?.canDownload == true) ...[
              const SizedBox(width: 8),
              EZButton(
                t.retry,
                height: 32,
                color: EZColors.accent,
                textColor: const Color(0xFF111111),
                onPressed: _busy ? null : () => _run(updater.downloadUpdate),
              ),
            ],
          ],
        );
      default:
        return Row(
          children: [
            if ((info?.releaseUrl ?? '').isNotEmpty)
              EZButton(
                t.viewRelease,
                height: 32,
                onPressed: () => openExternalUrl(context, info!.releaseUrl),
              ),
            const Spacer(),
            close,
            if (info?.canDownload == true) ...[
              const SizedBox(width: 8),
              EZButton(
                t.downloadAndInstall,
                height: 32,
                color: EZColors.accent,
                textColor: const Color(0xFF111111),
                onPressed: _busy ? null : () => _run(updater.downloadUpdate),
              ),
            ],
          ],
        );
    }
  }
}
