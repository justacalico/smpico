import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/devices.dart';
import '../core/downloads.dart';
import '../i18n.dart';
import '../settings.dart';
import '../theme.dart';
import 'common.dart';
import 'torbox_widgets.dart';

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
      parts.add(t.torboxEta(arg1: formatEta(eta)));
    }
  }
  return parts.join(' · ');
}

/// Human-readable status label for [j].
String downloadStateText(DownloadJob j) => switch (j.state) {
  DownloadState.torboxFetching =>
    j.torboxStage == 'stalled' ? t.torboxStalled : t.torboxFetching,
  DownloadState.downloading => t.downloading,
  DownloadState.paused => t.downloadPaused,
  DownloadState.unpacking => t.unpacking,
  DownloadState.done => t.successful,
  DownloadState.failed => t.error,
  DownloadState.waiting => t.waiting,
};

/// Status color for [j]. [activeColor] is used for downloading/unpacking.
Color downloadStateColor(DownloadJob j, {Color? activeColor}) =>
    switch (j.state) {
      DownloadState.done => EZColors.ok,
      DownloadState.failed => EZColors.bad,
      DownloadState.waiting || DownloadState.paused => EZColors.textDim,
      DownloadState.torboxFetching =>
        j.torboxStage == 'stalled' ? EZColors.warn : EZColors.accent,
      DownloadState.downloading || DownloadState.unpacking =>
        activeColor ?? EZColors.accent,
    };

/// Subtitle line shown below the title on download cards and queue rows.
String downloadSubtitle(DownloadJob j) =>
    j.error ??
    (j.state == DownloadState.torboxFetching
        ? torboxFetchSubtitle(j)
        : j.state == DownloadState.downloading ||
              j.state == DownloadState.paused
        ? transferSubtitle(j)
        : (j.outPath ?? j.url));

/// Progress fraction for [j], or null when indeterminate.
double? downloadProgressValue(DownloadJob j) =>
    j.state == DownloadState.torboxFetching
    ? (j.torboxProgress > 0 ? j.torboxProgress : null)
    : (j.progress > 0 ? j.progress : null);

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

  static bool showsFor(DownloadJob j) =>
      j.state.isPausable || j.state == DownloadState.paused;

  @override
  Widget build(BuildContext context) {
    final paused = job.state == DownloadState.paused;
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

/// Action buttons (copy log, retry, reconnect, pause/resume, remove) for [job].
class DownloadJobActions extends StatelessWidget {
  final DownloadJob job;
  final double iconSize;
  const DownloadJobActions(this.job, {super.key, this.iconSize = 24});

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (job.state == DownloadState.failed) ...[
          CopyDownloadLogButton(job, size: iconSize),
          const SizedBox(width: 4),
          EZIconButton(
            Icons.refresh,
            tooltip: t.retry,
            size: iconSize,
            onPressed: () => Downloads.instance.retry(job),
          ),
          const SizedBox(width: 4),
        ],
        if (job.state.isRestartable) ...[
          EZIconButton(
            Icons.refresh,
            tooltip: t.restartDownload,
            size: iconSize,
            onPressed: () => Downloads.instance.restart(job),
          ),
          const SizedBox(width: 4),
        ],
        if (PauseResumeButton.showsFor(job)) ...[
          PauseResumeButton(job, size: iconSize),
          const SizedBox(width: 4),
        ],
        EZIconButton(
          Icons.close,
          tooltip: t.remove,
          size: iconSize,
          onPressed: () => confirmRemoveDownload(context, job),
        ),
      ],
    );
  }
}

/// Linear progress bar for an active or paused [DownloadJob].
class DownloadProgressBar extends StatelessWidget {
  final DownloadJob job;
  final bool rounded;
  const DownloadProgressBar(this.job, {super.key, this.rounded = false});

  @override
  Widget build(BuildContext context) {
    final paused = job.state == DownloadState.paused;
    final progressValue = downloadProgressValue(job);
    final bar = LinearProgressIndicator(
      value: paused ? (progressValue ?? 0) : progressValue,
      minHeight: 3,
      backgroundColor: const Color(0xFF2C2C2C),
      valueColor: AlwaysStoppedAnimation(
        paused
            ? EZColors.textDim
            : job.state == DownloadState.torboxFetching &&
                  job.torboxStage == 'stalled'
            ? EZColors.warn
            : EZColors.accent,
      ),
    );
    if (!rounded) return bar;
    return ClipRRect(borderRadius: BorderRadius.circular(2), child: bar);
  }
}

/// Remove [j] from the queue, first asking whether to, since that deletes
/// its partial file. Skipped when nothing is deleted or the user turned the
/// question off ("Don't ask again", or the setting).
Future<void> confirmRemoveDownload(BuildContext context, DownloadJob j) async {
  final deletesFile = j.state != DownloadState.done && j.fileName != null;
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
