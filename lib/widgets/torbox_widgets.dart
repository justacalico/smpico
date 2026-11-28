import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/devices.dart';
import '../core/downloads.dart';
import '../i18n.dart';
import '../settings.dart';
import '../theme.dart';
import 'common.dart';

/// Subtitle text for a job in the TorBox fetch stage (progress, speed, ETA).
String torboxFetchSubtitle(DownloadJob j) {
  final parts = <String>['${(j.torboxProgress * 100).round()}%'];
  if (j.torboxSpeed > 0) {
    parts.add('${fmtBytes(j.torboxSpeed)}/s');
  }
  if (j.torboxEta > 0) {
    parts.add(t.torboxEta(arg1: formatTorBoxEta(j.torboxEta)));
  }
  return parts.join(' · ');
}

/// Subtitle text for a job transferring bytes: received / total, speed, ETA.
String transferSubtitle(DownloadJob j) {
  final parts = <String>[
    '${fmtBytes(j.received)} / ${j.total > 0 ? fmtBytes(j.total) : '?'}',
  ];
  if (j.reconnecting) {
    parts.add(t.downloadReconnecting);
  } else if (j.speed > 0) {
    parts.add('${fmtBytes(j.speed)}/s');
    if (j.total > j.received) {
      final eta = (j.total - j.received) ~/ j.speed;
      parts.add(t.torboxEta(arg1: formatTorBoxEta(eta)));
    }
  }
  return parts.join(' · ');
}

/// Explains why a download left TorBox for the original link, e.g. TorBox
/// itself failed the file. Shown under the progress line, so it reads as
/// context for the running download rather than as an error.
class TorBoxFallbackNote extends StatelessWidget {
  final String reason;
  final double fontSize;
  const TorBoxFallbackNote({
    super.key,
    required this.reason,
    this.fontSize = 10,
  });

  @override
  Widget build(BuildContext context) {
    final text = t.torboxFallbackNotice(arg1: reason);
    return Tooltip(
      message: text,
      child: Row(
        children: [
          Icon(Icons.info_outline, size: fontSize + 2, color: EZColors.warn),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              text,
              style: EZText.hint.copyWith(fontSize: fontSize),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

/// Copies a download's details and the recent app log to the clipboard.
class CopyDownloadLogButton extends StatelessWidget {
  final DownloadJob job;
  final double size;
  const CopyDownloadLogButton(this.job, {super.key, this.size = 24});

  @override
  Widget build(BuildContext context) => EZIconButton(
    Icons.content_copy,
    tooltip: t.copyLog,
    size: size,
    onPressed: () async {
      await Clipboard.setData(ClipboardData(text: job.diagnostics()));
      if (context.mounted) toast(context, t.logCopied);
    },
  );
}

/// Play/pause toggle for a download that can be paused or resumed.
class PauseResumeButton extends StatelessWidget {
  final DownloadJob job;
  final double size;
  const PauseResumeButton(this.job, {super.key, this.size = 24});

  static bool showsFor(DownloadJob j) => const {
    'waiting',
    'torbox_fetching',
    'downloading',
    'paused',
  }.contains(j.state);

  @override
  Widget build(BuildContext context) {
    final paused = job.state == 'paused';
    return EZIconButton(
      paused ? Icons.play_arrow : Icons.pause,
      tooltip: paused ? t.resumeDownload : t.pauseDownload,
      size: size,
      onPressed: () => paused
          ? Downloads.instance.resume(job)
          : Downloads.instance.pause(job),
    );
  }
}

/// Remove [j] from the queue, first asking whether to, since that deletes
/// its partial file. Skipped when nothing is deleted or the user turned the
/// question off ("Don't ask again", or the setting).
Future<void> confirmRemoveDownload(BuildContext context, DownloadJob j) async {
  final deletesFile = j.state != 'done' && j.fileName != null;
  if (deletesFile &&
      Settings.instance.get<bool>('confirm_remove_download', true)) {
    var dontAsk = false;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) => AlertDialog(
          backgroundColor: EZColors.panel,
          title: Text(t.removeDownloadTitle, style: EZText.section),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(t.removeDownloadBody, style: EZText.label),
              const SizedBox(height: 14),
              GestureDetector(
                onTap: () => setState(() => dontAsk = !dontAsk),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    EZCheckbox(
                      value: dontAsk,
                      onChanged: (v) => setState(() => dontAsk = v),
                    ),
                    const SizedBox(width: 8),
                    Text(t.dontAskAgain, style: EZText.label),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            EZButton(t.cancel, onPressed: () => Navigator.pop(ctx, false)),
            EZButton(
              t.remove,
              color: EZColors.bad,
              textColor: Colors.white,
              onPressed: () => Navigator.pop(ctx, true),
            ),
          ],
        ),
      ),
    );
    if (yes != true) return;
    if (dontAsk) await Settings.instance.set('confirm_remove_download', false);
  }
  await Downloads.instance.remove(j);
}

/// Format an ETA in seconds as a compact human-readable duration.
String formatTorBoxEta(int seconds) {
  if (seconds < 60) return '${seconds}s';
  final mins = seconds ~/ 60;
  final secs = seconds % 60;
  if (mins < 60) return secs > 0 ? '${mins}m ${secs}s' : '${mins}m';
  final hours = mins ~/ 60;
  final remMins = mins % 60;
  return remMins > 0 ? '${hours}h ${remMins}m' : '${hours}h';
}

/// Small badge showing whether a download comes from TorBox or the original link.
class DownloadSourceBadge extends StatelessWidget {
  final String source;
  final double fontSize;
  const DownloadSourceBadge({
    super.key,
    required this.source,
    this.fontSize = 9,
  });

  @override
  Widget build(BuildContext context) {
    final isTorBox = source == 'torbox';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: isTorBox
            ? EZColors.accent.withValues(alpha: 0.18)
            : const Color(0xFF333333),
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: isTorBox
              ? EZColors.accent.withValues(alpha: 0.5)
              : const Color(0xFF444444),
        ),
      ),
      child: Text(
        isTorBox ? t.torboxSourceTorBox : t.torboxSourceOriginal,
        style: TextStyle(
          color: isTorBox ? EZColors.accent : EZColors.textDim,
          fontSize: fontSize,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

/// One-time warning banner shown when TorBox rejected the configured API key.
class TorBoxKeyNoticeBanner extends StatelessWidget {
  final String notice;
  const TorBoxKeyNoticeBanner({super.key, required this.notice});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: EZColors.banner,
        border: Border.all(color: EZColors.bannerBorder),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          const Icon(Icons.warning_amber_rounded, size: 16, color: EZColors.warn),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              t.torboxKeyPausedNotice(arg1: notice),
              style: const TextStyle(
                color: EZColors.warn,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          EZIconButton(
            Icons.close,
            size: 20,
            onPressed: Downloads.instance.dismissTorBoxKeyNotice,
          ),
        ],
      ),
    );
  }
}
