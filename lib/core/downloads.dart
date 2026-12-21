import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../settings.dart';
import 'archive_extract.dart';
import 'archive_safe.dart';
import 'installer.dart';
import 'log.dart';
import 'paths.dart';
import 'tools.dart';
import 'torbox.dart';

/// Lifecycle state of a [DownloadJob].
enum DownloadState {
  waiting('waiting'),
  torboxFetching('torbox_fetching'),
  downloading('downloading'),
  paused('paused'),
  unpacking('unpacking'),
  done('done'),
  failed('failed');

  const DownloadState(this.wireName);

  /// Persisted (`downloads.json`) and MCP wire representation.
  final String wireName;

  /// Whether the job is actively in progress (counted in queue badges and
  /// shown with a live progress bar).
  bool get isActive =>
      this == waiting ||
      this == torboxFetching ||
      this == downloading ||
      this == unpacking;

  /// Whether the job occupies a concurrency slot in [Downloads].
  bool get usesSlot => this == downloading || this == unpacking;

  /// Whether the user can pause this job.
  bool get isPausable =>
      this == waiting || this == torboxFetching || this == downloading;

  /// Whether the user can restart/reconnect this job.
  bool get isRestartable => this == downloading || this == torboxFetching;

  /// Whether the job has not finished yet (in progress or paused).
  bool get isUnfinished => isActive || this == paused;

  static DownloadState? tryParse(String? raw) {
    for (final v in values) {
      if (v.wireName == raw) return v;
    }
    return null;
  }
}

/// Download + unpack jobs for PicoLand links (Yandex Disk, Google
/// Drive, SberDisk) — same sources as the original app.
class DownloadJob extends ChangeNotifier {
  final String id;
  final String title;
  final String url;
  final String kind;
  final Directory targetDir;

  DownloadState state = DownloadState.waiting;
  double progress = 0;
  int received = 0;
  int total = 0;

  /// Current transfer speed in bytes/s (smoothed), 0 when not transferring.
  /// Not persisted.
  int speed = 0;

  /// True while a dropped original-link transfer waits to reconnect.
  bool reconnecting = false;

  /// The in-flight [Downloads._run] call, so a restart can wait for the old
  /// attempt to let go of the .part file before starting a new one.
  Future<void>? _running;

  /// Set while [Downloads.pause] or [Downloads.restart] stops the transfer,
  /// so the cancelled run doesn't mark the job failed on its way out.
  bool _stopping = false;
  String? error;
  String? outPath;

  /// Set when the game should be installed right after download.
  Object? installAfter;

  /// The install job this download spawned, if any.
  InstallJob? chained;

  /// Name of the target file inside [targetDir], once known.
  String? fileName;

  /// Where the download bytes come from: `'torbox'` or `'original'`.
  String source = 'original';

  /// TorBox web download id, when created on TorBox.
  int? torboxId;

  /// TorBox fetch stage (`'fetching'` or `'stalled'`), not persisted.
  String? torboxStage;

  /// TorBox fetch progress (0..1), not persisted.
  double torboxProgress = 0;

  /// TorBox fetch speed in bytes/s, not persisted.
  int torboxSpeed = 0;

  /// TorBox fetch ETA in seconds, not persisted.
  int torboxEta = 0;

  /// TorBox detail text explaining why it fell back to the original link.
  String? fallbackReason;

  bool _forceOriginal = false;
  int _torboxPollGen = 0;
  int? _torboxFileId;
  String? _torboxFileName;
  String? _torboxLastLoggedState;

  CancelToken cancelToken = CancelToken();

  DownloadJob(this.id, this.title, this.url, this.kind, this.targetDir);

  /// Plain-text report of this job and the recent app log, for pasting into
  /// a bug report. Secrets are already redacted where they are logged.
  String diagnostics() {
    final b = StringBuffer()
      ..writeln('SMPico download report — ${DateTime.now().toIso8601String()}')
      ..writeln('title:    $title')
      ..writeln('url:      $url')
      ..writeln('kind:     $kind')
      ..writeln('source:   $source')
      ..writeln('state:    ${state.wireName}')
      ..writeln('file:     ${fileName ?? '-'}')
      ..writeln('received: $received / $total bytes')
      ..writeln('torboxId: ${torboxId ?? '-'}');
    if (fallbackReason != null) b.writeln('fallback: $fallbackReason');
    if (error != null) b.writeln('error:    $error');
    b.writeln('\n--- recent log ---');
    for (final line in recentLog()) {
      if (line.contains('device details refreshed')) continue;
      b.writeln(line);
    }
    return b.toString();
  }

  void _notify() => notifyListeners();
}

class Downloads extends ChangeNotifier {
  Downloads({
    this._downloadsDir,
    Dio? dio,
    TorBoxClient? torbox,
    DateTime Function()? clock,
    this._torboxPollInterval = const Duration(seconds: 5),
    this._speedSampleInterval = const Duration(seconds: 1),
    this._retryDelay = const Duration(seconds: 2),
    this._stallTimeout = const Duration(seconds: 45),
  }) : _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 20),
               receiveTimeout: const Duration(minutes: 5),
             ),
           ),
       _torbox = torbox ?? TorBoxClient(clock: clock);

  static final Downloads instance = Downloads();

  final Directory? _downloadsDir;
  final Dio _dio;
  final TorBoxClient _torbox;
  final Duration _torboxPollInterval;
  final Duration _speedSampleInterval;
  final Duration _retryDelay;

  /// How long a transfer may receive nothing before it counts as dropped.
  /// A dead route (a VPN switched off, say) otherwise hangs until dio's
  /// 5-minute receive timeout.
  final Duration _stallTimeout;

  /// Reconnects allowed in a row without new bytes before a drop is fatal.
  static const _maxRetriesWithoutProgress = 4;

  /// Hard cap on reconnects per run, so a link that dies every few KB
  /// doesn't loop forever.
  static const _maxRetriesTotal = 30;

  TorBoxClient get torbox => _torbox;

  String? _noticedRejectedKey;
  String? _torboxKeyNotice;

  /// One-time notice shown in the download queue when TorBox rejected the key.
  /// Cleared automatically when the saved key changes.
  String? get torboxKeyNotice {
    _syncTorBoxKeyState();
    return _torboxKeyNotice;
  }

  /// Whether TorBox is enabled, has a saved API key, and is not currently
  /// paused for this session (rejected key or rate-limit cooldown).
  bool get isTorBoxUsable {
    final apiKey = Settings.instance.get<String>('torbox_api_key', '').trim();
    _syncTorBoxKeyState(apiKey: apiKey);
    if (apiKey.isEmpty || !Settings.instance.torboxEnabled) return false;
    return !_torbox.isPausedForKey(apiKey);
  }

  /// Check TorBox cache for [urls] using the shared session pause state.
  Future<Set<String>> checkTorBoxCacheFor(Iterable<String> urls) async {
    final apiKey = Settings.instance.get<String>('torbox_api_key', '').trim();
    _syncTorBoxKeyState(apiKey: apiKey);
    if (apiKey.isEmpty ||
        !Settings.instance.torboxEnabled ||
        _torbox.isPausedForKey(apiKey)) {
      return const {};
    }
    final res = await _torbox.checkCached(urls, apiKey: apiKey);
    if (!res.isOk) {
      _recordTorBoxSessionError(res, apiKey);
      return const {};
    }
    return res.data ?? const {};
  }

  void dismissTorBoxKeyNotice() {
    if (_torboxKeyNotice != null) {
      _torboxKeyNotice = null;
      notifyListeners();
    }
  }

  /// Clear any session key-rejection pause if the saved key has changed.
  void syncTorBoxKey() {
    if (_syncTorBoxKeyState()) {
      notifyListeners();
    }
  }

  bool _syncTorBoxKeyState({String? apiKey}) {
    final currentKey =
        apiKey ?? Settings.instance.get<String>('torbox_api_key', '').trim();
    final clearedClient = _torbox.syncKey(currentKey);
    var clearedNotice = false;
    if (_noticedRejectedKey != null && _noticedRejectedKey != currentKey) {
      _noticedRejectedKey = null;
      _torboxKeyNotice = null;
      clearedNotice = true;
    }
    return clearedClient || clearedNotice;
  }

  Future<Directory> _resolveDir() async =>
      _downloadsDir ?? await AppPaths.downloads();

  final List<DownloadJob> jobs = [];

  File? _metaFile;
  bool _restored = false;

  /// Reload queued/interrupted downloads and resume them. Safe to call once
  /// at startup; subsequent calls are no-ops.
  Future<void> init() async {
    if (_restored) return;
    _restored = true;
    final dir = await _resolveDir();
    await dir.create(recursive: true);
    final meta = _metaFile = File(p.join(dir.path, 'downloads.json'));
    if (!await meta.exists()) return;
    List<dynamic> metas;
    try {
      metas = jsonDecode(await meta.readAsString()) as List;
    } catch (e) {
      dlog('downloads.json unreadable: $e');
      return;
    }
    final toPoll = <DownloadJob>[];
    for (final m in metas.whereType<Map>()) {
      final job = DownloadJob(
        '${m['id'] ?? DateTime.now().millisecondsSinceEpoch}',
        m['title'] ?? 'download',
        m['url'] ?? '',
        m['kind'] ?? 'direct',
        dir,
      );
      job.fileName = m['fileName'] as String?;
      job.source = m['source'] == 'torbox' ? 'torbox' : 'original';
      job.torboxId = (m['torboxId'] as num?)?.toInt();
      job.fallbackReason = m['fallbackReason'] as String?;
      final opts = m['installAfter'];
      if (opts is Map) job.installAfter = _optionsFromMap(opts);

      final savedState = DownloadState.tryParse(m['state'] as String?);
      if (savedState == DownloadState.failed) {
        job.state = DownloadState.failed;
        job.error = m['error'] as String?;
        job._forceOriginal = job.source == 'original';
      } else if (savedState == DownloadState.torboxFetching &&
          job.torboxId != null) {
        job.state = DownloadState.torboxFetching;
        job.source = 'torbox';
        job.torboxStage = 'fetching';
        toPoll.add(job);
      } else if (savedState == DownloadState.paused) {
        job.state = DownloadState.paused;
        job._forceOriginal = job.source == 'original' && job.fileName != null;
        final name = job.fileName;
        if (name != null) {
          final part = File(p.join(dir.path, '$name.part'));
          if (part.existsSync()) job.received = part.lengthSync();
        }
      } else if (job.source == 'original' && job.fileName != null) {
        job._forceOriginal = true;
      }

      jobs.add(job);
      dlog('download restored: ${job.title} (${job.fileName ?? '?'})');
    }
    notifyListeners();
    final apiKey = Settings.instance.get<String>('torbox_api_key', '').trim();
    final enabled = Settings.instance.torboxEnabled;
    for (final job in toPoll) {
      if (apiKey.isNotEmpty && enabled) {
        unawaited(_pollTorBoxFetch(job, apiKey, immediate: true));
      } else {
        _fallbackFromFetch(job);
      }
    }
    _pump();
  }

  Future<void> _persist() async {
    final f = _metaFile;
    if (f == null) return;
    final active = jobs
        .where(
          (j) =>
              j.state.isUnfinished ||
              // kept so Retry (resuming the .part) and Remove (deleting it)
              // still work after a restart
              (j.state == DownloadState.failed && j.fileName != null),
        )
        .map(
          (j) => {
            'id': j.id,
            'title': j.title,
            'url': j.url,
            'kind': j.kind,
            'fileName': j.fileName,
            'source': j.source,
            'torboxId': j.torboxId,
            if (j.fallbackReason != null) 'fallbackReason': j.fallbackReason,
            'state':
                j.state == DownloadState.torboxFetching ||
                    j.state == DownloadState.failed ||
                    j.state == DownloadState.paused
                ? j.state.wireName
                : DownloadState.waiting.wireName,
            if (j.state == DownloadState.failed && j.error != null)
              'error': j.error,
            'installAfter': _optionsToMap(j.installAfter),
          },
        )
        .toList();
    await f.writeAsString(jsonEncode(active));
  }

  Map<String, dynamic>? _optionsToMap(Object? o) {
    if (o is! InstallOptions) return null;
    return {
      'method': o.method.name,
      'packageSuffix': o.packageSuffix,
      'newKey': o.newKey,
      'keepSdkMeta': o.keepSdkMeta,
      'storeInstaller': o.storeInstaller,
      'cacheFolder': o.cacheFolder,
      'downloadOnly': o.downloadOnly,
    };
  }

  InstallOptions _optionsFromMap(Map m) => InstallOptions(
    method: InstallMethod.values.firstWhere(
      (e) => e.name == m['method'],
      orElse: () => InstallMethod.auto,
    ),
    packageSuffix: m['packageSuffix'] ?? '',
    newKey: m['newKey'] ?? false,
    keepSdkMeta: m['keepSdkMeta'] ?? false,
    storeInstaller: m['storeInstaller'] ?? false,
    cacheFolder: m['cacheFolder'],
    downloadOnly: m['downloadOnly'] ?? false,
  );

  Future<DownloadJob> enqueue({
    required String title,
    required String url,
    required String kind,
    Object? installAfter,
  }) async {
    final dir = await _resolveDir();
    await dir.create(recursive: true);
    _metaFile ??= File(p.join(dir.path, 'downloads.json'));
    final job = DownloadJob(
      '${DateTime.now().millisecondsSinceEpoch}',
      title,
      url,
      kind,
      dir,
    );
    job.installAfter = installAfter;
    jobs.insert(0, job);
    notifyListeners();
    _persist();
    dlog('download queued: $title ($kind) $url');
    _pump();
    return job;
  }

  int get _maxConcurrent {
    final v = Settings.instance.get<int>('max_concurrent_downloads', 3);
    return v < 1 ? 1 : v;
  }

  /// Start waiting jobs while there is a free slot.
  void _pump() {
    var slots = _maxConcurrent - jobs.where((j) => j.state.usesSlot).length;
    for (final j
        in jobs
            .where((j) => j.state == DownloadState.waiting)
            .toList()
            .reversed) {
      if (slots <= 0) break;
      slots--;
      j._running = _run(j);
    }
  }

  Future<String?> _resolveUrl(DownloadJob job) async {
    switch (job.kind) {
      case 'yandex':
        // cloud-api.yandex.net/v1/disk/public/resources?public_key=URL
        final r = await _dio.get(
          'https://cloud-api.yandex.net/v1/disk/public/resources/download',
          queryParameters: {'public_key': job.url},
        );
        return r.data['href'] as String?;
      case 'gdrive':
        final m = RegExp(r'[-\w]{25,}').firstMatch(job.url);
        final id = m?.group(0);
        if (id == null) return null;
        return 'https://drive.usercontent.google.com/download?id=$id&export=download&confirm=t';
      case 'sber':
        // apigw.sberdisk.ru/share/link → files.sberdisk.ru download
        final r = await _dio.get(
          'https://apigw.sberdisk.ru/share/link',
          queryParameters: {'url': job.url},
        );
        final data = r.data is String ? jsonDecode(r.data) : r.data;
        return data['downloadUrl'] as String? ?? job.url;
      default:
        return job.url; // direct / tg links handled elsewhere
    }
  }

  String? _recordTorBoxSessionError(TorBoxResult<dynamic> res, String apiKey) {
    final detail = res.detail != null
        ? TorBoxClient.redact(res.detail!, apiKey: apiKey)
        : null;
    if (res.outcome == TorBoxOutcome.keyUnusable) {
      _torbox.recordKeyUnusable(apiKey);
      if (_noticedRejectedKey != apiKey) {
        _noticedRejectedKey = apiKey;
        _torboxKeyNotice = detail ?? 'TorBox API key was rejected';
        notifyListeners();
      }
      dlog('torbox paused (key unusable): ${res.errorCode}');
    } else if (res.outcome == TorBoxOutcome.rateLimited) {
      _torbox.recordRateLimited(retryAt: res.retryAt);
      dlog('torbox paused (rate limited): ${res.errorCode}');
    } else {
      dlog('torbox fallback (${res.outcome.name}): ${detail ?? res.errorCode}');
    }
    return detail;
  }

  Future<void> _handleTorBoxError(
    DownloadJob job,
    TorBoxResult<dynamic> res,
    String apiKey,
  ) async {
    final detail = _recordTorBoxSessionError(res, apiKey);
    if (detail != null && detail.isNotEmpty) {
      job.fallbackReason = detail;
    }
  }

  Future<
    ({
      bool fetching,
      String? cdnUrl,
      int? webId,
      String? fileName,
      String? apiKey,
    })?
  >
  _tryTorBox(DownloadJob job) async {
    if (job._forceOriginal) return null;

    final apiKey = Settings.instance.get<String>('torbox_api_key', '').trim();
    _syncTorBoxKeyState(apiKey: apiKey);
    if (apiKey.isEmpty ||
        !Settings.instance.torboxEnabled ||
        _torbox.isPausedForKey(apiKey)) {
      return null;
    }

    int webId;
    if (job.torboxId != null) {
      webId = job.torboxId!;
    } else {
      if (!await _torbox.isSupported(job.url)) {
        dlog('torbox skipped: host not supported for ${job.title}');
        return null;
      }

      final onMiss = Settings.instance.get<String>('torbox_on_miss', 'fetch');
      final created = await _torbox.createWebDownload(
        job.url,
        apiKey: apiKey,
        addOnlyIfCached: onMiss == 'original',
      );
      if (!created.isOk) {
        await _handleTorBoxError(job, created, apiKey);
        return null;
      }
      webId = created.data!;
      job.torboxId = webId;
      dlog(
        'torbox job created: webId=$webId for ${job.title} '
        '(on miss: $onMiss)',
      );
    }

    int fileId;
    String? preferredFileName;
    if (job._torboxFileId != null) {
      fileId = job._torboxFileId!;
      preferredFileName = job._torboxFileName;
    } else {
      final statusRes = await _torbox.getStatus(
        webId,
        apiKey: apiKey,
        bypassCache: true,
      );
      if (!statusRes.isOk) {
        await _handleTorBoxError(job, statusRes, apiKey);
        return null;
      }

      final status = statusRes.data!;
      if (await _handleUnusableTorBoxStatus(job, status, webId, apiKey)) {
        return null;
      }
      if (status.stage == TorBoxStage.fetching ||
          status.stage == TorBoxStage.stalled) {
        _applyTorBoxFetchStatus(job, status);
        _logTorBoxState(job, webId, status);
        job.source = 'torbox';
        job.state = DownloadState.torboxFetching;
        job.fallbackReason = null;
        job._notify();
        notifyListeners();
        _persist();
        _pump();
        unawaited(_pollTorBoxFetch(job, apiKey));
        return (
          fetching: true,
          cdnUrl: null,
          webId: webId,
          fileName: null,
          apiKey: apiKey,
        );
      }
      fileId = status.primaryFileId;
      preferredFileName = status.fileName;
      job._torboxFileId = fileId;
      job._torboxFileName = preferredFileName;
    }

    final linkRes = await _torbox.requestDownloadLink(
      webId,
      apiKey: apiKey,
      fileId: fileId,
    );
    if (!linkRes.isOk) {
      await _handleTorBoxError(job, linkRes, apiKey);
      return null;
    }

    return (
      fetching: false,
      cdnUrl: linkRes.data!,
      webId: webId,
      fileName: preferredFileName,
      apiKey: apiKey,
    );
  }

  Future<bool> _handleUnusableTorBoxStatus(
    DownloadJob job,
    TorBoxWebStatus status,
    int webId,
    String apiKey,
  ) async {
    if (status.stage == TorBoxStage.failed) {
      job.fallbackReason =
          status.errorText ??
          (status.downloadState.isNotEmpty
              ? status.downloadState
              : 'TorBox fetch failed');
      job.torboxId = null;
      dlog('torbox fetch failed for webId=$webId: ${job.fallbackReason}');
      return true;
    }
    if (status.isMultiFile) {
      job.fallbackReason = 'Multi-file item on TorBox';
      dlog(
        'torbox multi-file fallback for webId=$webId (${status.files.length} files)',
      );
      job.torboxId = null;
      await _cleanupTorBox(webId, apiKey);
      return true;
    }
    return false;
  }

  /// Log the TorBox fetch state when it changes, so a long fetch shows up
  /// in the log instead of looking frozen.
  void _logTorBoxState(DownloadJob job, int webId, TorBoxWebStatus status) {
    final key = '${status.stage.name}|${status.downloadState}';
    if (job._torboxLastLoggedState == key) return;
    job._torboxLastLoggedState = key;
    final pct = (status.progress * 100).toStringAsFixed(0);
    dlog(
      'torbox webId=$webId ${status.stage.name}: '
      '"${status.downloadState}" $pct% '
      'speed=${status.speed}B/s eta=${status.eta}s',
    );
  }

  void _applyTorBoxFetchStatus(DownloadJob job, TorBoxWebStatus status) {
    job.torboxStage = status.stage.name;
    job.torboxProgress = status.progress;
    job.torboxSpeed = status.speed;
    job.torboxEta = status.eta;
  }

  void _clearTorBoxFetchFields(DownloadJob job) {
    job.torboxStage = null;
    job.torboxProgress = 0;
    job.torboxSpeed = 0;
    job.torboxEta = 0;
  }

  void _fallbackFromFetch(DownloadJob job) {
    _clearTorBoxFetchFields(job);
    job._forceOriginal = true;
    job.source = 'original';
    job.state = DownloadState.waiting;
    job._notify();
    notifyListeners();
    _persist();
    _pump();
  }

  Future<void> _pollTorBoxFetch(
    DownloadJob job,
    String apiKey, {
    bool immediate = false,
  }) async {
    final gen = ++job._torboxPollGen;
    var first = true;
    while (job.state == DownloadState.torboxFetching &&
        job._torboxPollGen == gen &&
        !job.cancelToken.isCancelled) {
      if (!first || !immediate) {
        await Future<void>.delayed(_torboxPollInterval);
      }
      first = false;
      if (job.state != DownloadState.torboxFetching ||
          job._torboxPollGen != gen ||
          job.cancelToken.isCancelled) {
        return;
      }
      final webId = job.torboxId;
      if (webId == null) return;

      // Bypass TorBox's response cache: a cached mylist can report a stale
      // "processing" state for minutes after the fetch has already failed.
      final statusRes = await _torbox.getStatus(
        webId,
        apiKey: apiKey,
        bypassCache: true,
      );
      if (job.state != DownloadState.torboxFetching ||
          job._torboxPollGen != gen ||
          job.cancelToken.isCancelled) {
        return;
      }
      if (!statusRes.isOk) {
        await _handleTorBoxError(job, statusRes, apiKey);
        _fallbackFromFetch(job);
        return;
      }

      final status = statusRes.data!;
      if (await _handleUnusableTorBoxStatus(job, status, webId, apiKey)) {
        _fallbackFromFetch(job);
        return;
      }
      _logTorBoxState(job, webId, status);
      if (status.stage == TorBoxStage.ready) {
        job._torboxFileId = status.primaryFileId;
        job._torboxFileName = status.fileName;
        job.torboxStage = null;
        job.torboxProgress = 1;
        job.torboxSpeed = 0;
        job.torboxEta = 0;
        job.source = 'torbox';
        job.state = DownloadState.waiting;
        job._notify();
        notifyListeners();
        _persist();
        _pump();
        return;
      }

      _applyTorBoxFetchStatus(job, status);
      job._notify();
    }
  }

  Future<void> _cleanupTorBox(int webId, String apiKey) async {
    try {
      final res = await _torbox.deleteWebDownload(webId, apiKey: apiKey);
      if (!res.isOk) {
        dlog(
          'torbox delete failed for webId=$webId: '
          '${TorBoxClient.redact(res.detail ?? '${res.errorCode}', apiKey: apiKey)}',
        );
      }
    } catch (e) {
      dlog(
        'torbox delete error for webId=$webId: '
        '${TorBoxClient.redact('$e', apiKey: apiKey)}',
      );
    }
  }

  Future<String> _transferUrl(
    DownloadJob job,
    String downloadUrl, {
    String? preferredFileName,
    bool logUrl = true,
  }) async {
    if (logUrl) {
      dlog('download resolved (${job.kind}): $downloadUrl');
    } else {
      dlog('download resolved (torbox): webId=${job.torboxId}');
    }
    job.fileName ??= _uniqueName(
      job,
      preferredFileName ?? _fileName(downloadUrl) ?? '${job.title}.bin',
    );
    _persist();
    final out = File(p.join(job.targetDir.path, job.fileName!));
    final part = File('${out.path}.part');
    var offset = await part.exists() ? await part.length() : 0;
    if (await out.exists()) {
      // finished before the last shutdown; just needs bookkeeping
      if (await part.exists()) await part.delete();
      return out.path;
    }
    dlog(
      'download start: ${job.title} -> ${out.path}'
      '${offset > 0 ? ' (resuming at $offset bytes)' : ''}',
    );

    final headers = <String, dynamic>{'User-Agent': 'Mozilla/5.0 SMPico'};
    if (offset > 0) headers['Range'] = 'bytes=$offset-';
    final res = await _dio.get<ResponseBody>(
      downloadUrl,
      cancelToken: job.cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        followRedirects: true,
        headers: headers,
      ),
    );
    job.reconnecting = false;
    final status = res.statusCode ?? 0;
    var append = false;
    if (offset > 0 && status == 206) {
      append = true;
      final m = RegExp(r'/(\d+)')
          .firstMatch(res.headers.value('content-range') ?? '');
      job.total = m != null ? int.parse(m.group(1)!) : 0;
    } else {
      if (offset > 0) {
        if (status == 416 && _rangeSatisfies(res, offset)) {
          await part.rename(out.path);
          return out.path;
        }
        offset = 0;
      }
      job.total = int.tryParse(res.headers.value('content-length') ?? '') ?? 0;
    }

    final raf = await part.open(
      mode: append ? FileMode.append : FileMode.write,
    );
    var received = offset;
    job.received = offset;
    var lastNotify = 0;
    var sampleAt = DateTime.now().millisecondsSinceEpoch;
    var sampleBytes = received;
    job.speed = 0;
    // Sample speed on a timer, not per chunk: a stalled connection sends no
    // chunks, and the card must still drop to 0 instead of freezing on the
    // last speed until the receive timeout fires.
    final speedTimer = Timer.periodic(_speedSampleInterval, (_) {
      final at = DateTime.now().millisecondsSinceEpoch;
      final elapsed = at - sampleAt;
      if (elapsed <= 0) return;
      final inst = (received - sampleBytes) * 1000 ~/ elapsed;
      // smoothed so the number doesn't jitter; a dead window reads as 0
      job.speed = inst == 0 || job.speed == 0
          ? inst
          : (inst * 0.3 + job.speed * 0.7).round();
      sampleAt = at;
      sampleBytes = received;
      job._notify();
    });
    try {
      final body = _untilCancelled(res.data!.stream, job.cancelToken);
      await for (final chunk in body.timeout(_stallTimeout)) {
        await raf.writeFrom(chunk);
        received += chunk.length;
        job.received = received;
        job.progress = job.total > 0 ? received / job.total : 0;
        // notify at ~7fps so fast downloads don't rebuild the UI per chunk
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - lastNotify > 150) {
          lastNotify = now;
          job._notify();
        }
      }
    } finally {
      speedTimer.cancel();
      job.speed = 0;
      await raf.close();
    }
    if (job.total > 0 && received < job.total) {
      throw StateError('incomplete download ($received/${job.total})');
    }
    await part.rename(out.path);
    return out.path;
  }

  Future<void> _run(DownloadJob job) async {
    job.state = DownloadState.downloading;
    job._notify();
    try {
      final tb = await _tryTorBox(job);
      if (tb != null) {
        if (tb.fetching) return;
        job.source = 'torbox';
        job.torboxId = tb.webId;
        job.fallbackReason = null;
        job._notify();
        try {
          final outPath = await _transferUrl(
            job,
            tb.cdnUrl!,
            preferredFileName: tb.fileName,
            logUrl: false,
          );
          await _cleanupTorBox(tb.webId!, tb.apiKey!);
          await _finish(job, outPath);
          return;
        } catch (e) {
          if (job.cancelToken.isCancelled) rethrow;
          final safe = TorBoxClient.redact(
            '$e',
            apiKey: tb.apiKey,
            downloadUrl: tb.cdnUrl,
          );
          dlog('torbox transfer failed, falling back to original: $safe');
          job.fallbackReason = safe;
          // The original link starts a fresh file under its own name, so
          // the TorBox partial would never be resumed or cleaned up.
          await _deletePart(job, 'torbox partial dropped');
          job.source = 'original';
          job.fileName = null;
          job.received = 0;
          job.total = 0;
          job.progress = 0;
          job._notify();
        }
      }

      job.source = 'original';
      job._notify();
      final outPath = await _transferOriginal(job);
      await _finish(job, outPath);
      return;
    } catch (e) {
      if (job.cancelToken.isCancelled && job._stopping) {
        // pause/restart sets the next state itself
        job.speed = 0;
      } else {
        job.state = DownloadState.failed;
        final apiKey = Settings.instance
            .get<String>('torbox_api_key', '')
            .trim();
        job.error = TorBoxClient.redact('$e', apiKey: apiKey);
        if (job.cancelToken.isCancelled) {
          dlog('download stopped: ${job.title}');
        } else {
          dlog('download FAILED: ${job.title}: ${job.error}');
        }
      }
    }
    job._notify();
    notifyListeners();
    _persist();
    _pump();
  }

  /// [body] that ends with the cancel error once [token] is cancelled. Dio
  /// only cancels the request itself: once the body is streaming, a cancel
  /// leaves the `await for` waiting on a connection that may never speak
  /// again (exactly the dead-VPN case a restart is for).
  static Stream<Uint8List> _untilCancelled(
    Stream<Uint8List> body,
    CancelToken token,
  ) {
    late final StreamController<Uint8List> out;
    StreamSubscription<Uint8List>? sub;
    out = StreamController<Uint8List>(
      onListen: () {
        sub = body.listen(out.add, onError: out.addError, onDone: out.close);
        token.whenCancel.then((e) {
          if (out.isClosed) return;
          out.addError(e);
          out.close();
          sub?.cancel();
        });
      },
      onPause: () => sub?.pause(),
      onResume: () => sub?.resume(),
      onCancel: () => sub?.cancel(),
    );
    return out.stream;
  }

  /// Download from the original link, reconnecting when the connection
  /// drops. Each attempt resolves the link again, since hoster links such as
  /// Yandex's expire, and resumes the .part file with a Range request.
  Future<String> _transferOriginal(DownloadJob job) async {
    var total = 0;
    var withoutProgress = 0;
    while (true) {
      final before = job.received;
      try {
        final resolved = await _resolveUrl(job);
        if (resolved == null) throw Exception('could not resolve link');
        return await _transferUrl(job, resolved);
      } catch (e) {
        if (job.cancelToken.isCancelled || !_isRetryable(e)) {
          job.reconnecting = false;
          rethrow;
        }
        withoutProgress = job.received > before ? 0 : withoutProgress + 1;
        total++;
        if (withoutProgress > _maxRetriesWithoutProgress ||
            total > _maxRetriesTotal) {
          job.reconnecting = false;
          dlog('download giving up after $total reconnects: ${job.title}');
          rethrow;
        }
        // 2s, 4s, 8s, 16s while nothing arrives; back to 2s after progress
        final backoff = withoutProgress == 0 ? 1 : 1 << (withoutProgress - 1);
        final wait = _retryDelay * backoff;
        dlog(
          'download dropped at ${job.received} bytes, reconnecting in '
          '${wait.inMilliseconds}ms (attempt $total): ${job.title}: $e',
        );
        job.reconnecting = true;
        job.speed = 0;
        job._notify();
        await Future.any([
          Future<void>.delayed(wait),
          job.cancelToken.whenCancel,
        ]);
        if (job.cancelToken.isCancelled) {
          job.reconnecting = false;
          rethrow;
        }
      }
    }
  }

  /// Whether a failed transfer is worth reconnecting: dropped connections,
  /// timeouts, server errors, and expired links. Not 404s or local errors.
  static bool _isRetryable(Object e) {
    if (e is DioException) {
      switch (e.type) {
        case DioExceptionType.cancel:
          return false;
        case DioExceptionType.badResponse:
          final code = e.response?.statusCode ?? 0;
          return code >= 500 || const {403, 408, 410, 429}.contains(code);
        case DioExceptionType.unknown:
          final inner = e.error;
          return inner is IOException || inner is TimeoutException;
        default:
          return true; // connection errors and timeouts
      }
    }
    if (e is StateError) return e.message.startsWith('incomplete download');
    return e is IOException || e is TimeoutException;
  }

  bool _rangeSatisfies(Response res, int have) {
    final m = RegExp(r'\*/(\d+)')
        .firstMatch(res.headers.value('content-range') ?? '');
    return m != null && int.parse(m.group(1)!) == have;
  }

  Future<void> _finish(DownloadJob job, String path) async {
    job.outPath = path;
    job.progress = 1;
    job.state = DownloadState.done;
    dlog('download done: ${job.title} -> ${job.outPath}');
    final opts = job.installAfter;
    if (opts != null) {
      // chain into the install queue like the original does
      dlog('chaining install: ${job.title} (${job.outPath})');
      job.chained = Installer.instance.enqueue(
        path,
        job.title,
        opts is InstallOptions ? opts : InstallOptions(),
        fromDownload: job,
      );
    }
    job._notify();
    notifyListeners();
    _persist();
    _pump();
  }

  /// Pick a name no other job uses and nothing on disk occupies, so two
  /// downloads that resolve to the same filename never share a .part file
  /// or reuse each other's finished output. Runs synchronously right after
  /// the name is known, so concurrent jobs can't race for the same name.
  String _uniqueName(DownloadJob job, String wanted) {
    final base = p.basename(wanted);
    bool taken(String n) {
      if (jobs.any((o) => !identical(o, job) && o.fileName == n)) return true;
      final f = p.join(job.targetDir.path, n);
      return File(f).existsSync() ||
          File('$f.part').existsSync() ||
          Directory(f).existsSync();
    }

    if (!taken(base)) return base;
    // insert the counter before the first dot so multi-extension names
    // (game.7z.001) keep their full suffix
    final dot = base.indexOf('.', 1);
    final stem = dot > 0 ? base.substring(0, dot) : base;
    final ext = dot > 0 ? base.substring(dot) : '';
    for (var i = 2; ; i++) {
      final n = '$stem ($i)$ext';
      if (!taken(n)) return n;
    }
  }

  String? _fileName(String url) {
    final m = RegExp(r'filename=([^&]+)').firstMatch(url);
    if (m != null) {
      try {
        return Uri.decodeComponent(m.group(1)!);
      } catch (_) {}
    }
    final seg = Uri.tryParse(url)?.pathSegments;
    if (seg != null && seg.isNotEmpty && seg.last.contains('.')) {
      return Uri.decodeComponent(seg.last);
    }
    return null;
  }

  /// Switch a job currently in TorBox fetch to the original link, deleting
  /// its TorBox entry so abandoned fetches do not pile up.
  Future<void> switchToOriginal(DownloadJob job) async {
    if (job.state != DownloadState.torboxFetching) return;
    job._torboxPollGen++;
    final webId = job.torboxId;
    job.torboxId = null;
    job._torboxFileId = null;
    job._torboxFileName = null;
    _clearTorBoxFetchFields(job);
    job._forceOriginal = true;
    job.source = 'original';
    job.state = DownloadState.waiting;
    job._notify();
    notifyListeners();
    _persist();

    if (webId != null) {
      final apiKey = Settings.instance.get<String>('torbox_api_key', '').trim();
      if (apiKey.isNotEmpty) {
        await _cleanupTorBox(webId, apiKey);
      }
    }
    _pump();
  }

  Future<void> cancel(DownloadJob job) async {
    job._torboxPollGen++;
    job.cancelToken.cancel();
    final webId = job.torboxId;
    job.torboxId = null;
    job._torboxFileId = null;
    job._torboxFileName = null;
    _clearTorBoxFetchFields(job);
    job.state = DownloadState.failed;
    job.error = 'cancelled';
    job._notify();
    notifyListeners();
    _persist();
    _pump();
    if (webId != null) {
      final apiKey = Settings.instance.get<String>('torbox_api_key', '').trim();
      if (apiKey.isNotEmpty) {
        await _cleanupTorBox(webId, apiKey);
      }
    }
  }

  /// Retry a failed download, trying TorBox first again and reusing any
  /// persisted TorBox download id.
  void retry(DownloadJob job) {
    if (job.state != DownloadState.failed) return;
    job._torboxPollGen++;
    job.cancelToken = CancelToken();
    job._forceOriginal = false;
    job._torboxFileId = null;
    job._torboxFileName = null;
    _clearTorBoxFetchFields(job);
    job.error = null;
    job.fallbackReason = null;
    job.outPath = null;
    job.progress = 0;
    job.received = 0;
    job.total = 0;
    job.state = DownloadState.waiting;
    job._notify();
    notifyListeners();
    _persist();
    _pump();
  }

  /// Start a download over: drop its current connection (or TorBox poll)
  /// and queue it again, resuming from the .part file. For a transfer stuck
  /// on a dead network; a failed job is simply retried.
  Future<void> restart(DownloadJob job) async {
    if (job.state == DownloadState.failed) return retry(job);
    if (!job.state.isRestartable) return;
    dlog('download restarted by user: ${job.title}');
    job._torboxPollGen++;
    await _stop(job, 'restarted');
    job.state = DownloadState.failed;
    retry(job);
  }

  /// Cancel [job]'s transfer and wait for its run to let go of the .part,
  /// without the run marking the job failed.
  Future<void> _stop(DownloadJob job, String why) async {
    job._stopping = true;
    try {
      job.cancelToken.cancel(why);
      final run = job._running;
      if (run != null) await run;
    } finally {
      job._stopping = false;
    }
  }

  /// Pause a queued, fetching or downloading job. The .part file and any
  /// TorBox entry are kept, so [resume] picks up where it stopped.
  Future<void> pause(DownloadJob job) async {
    if (!job.state.isPausable) return;
    final wasDownloading = job.state == DownloadState.downloading;
    job._torboxPollGen++;
    // set first, so the run (and _pump) see it as paused at once
    job.state = DownloadState.paused;
    job.reconnecting = false;
    job.speed = 0;
    job._notify();
    notifyListeners();
    if (wasDownloading) await _stop(job, 'paused');
    // it may have finished in the meantime
    if (job.state == DownloadState.done ||
        job.state == DownloadState.unpacking) {
      return;
    }
    job.state = DownloadState.paused;
    job.speed = 0;
    dlog('download paused at ${job.received} bytes: ${job.title}');
    job._notify();
    notifyListeners();
    _persist();
    _pump();
  }

  /// Queue a paused job again; it resumes from its .part file.
  void resume(DownloadJob job) {
    if (job.state != DownloadState.paused) return;
    dlog('download resumed: ${job.title}');
    job.cancelToken = CancelToken();
    job.error = null;
    job.state = DownloadState.waiting;
    job._notify();
    notifyListeners();
    _persist();
    _pump();
  }

  /// Drop [job] from the queue and delete its partial `.part` file, if any.
  ///
  /// [cancel] keeps the `.part` so Retry can resume; removing is where the
  /// download is given up, so the partial bytes go too. A finished file is
  /// never touched. An active job is cancelled first.
  Future<void> remove(DownloadJob job) async {
    if (job.state.isUnfinished) await cancel(job);
    jobs.remove(job);
    notifyListeners();
    _persist();
    await _deletePart(job, 'download removed');
  }

  /// Delete [job]'s partial `.part` file, if it has one. [why] prefixes the
  /// log line. Errors are logged, never thrown.
  Future<void> _deletePart(DownloadJob job, String why) async {
    final name = job.fileName;
    if (name == null) return;
    final part = File(p.join(job.targetDir.path, '$name.part'));
    try {
      if (await part.exists()) {
        await part.delete();
        dlog('$why: ${job.title}, deleted ${part.path}');
      }
    } catch (e) {
      dlog('$why: ${job.title}, could not delete ${part.path}: $e');
    }
  }

  /// Unpack an archive (zip via archive package, rar/7z via tools).
  Future<Directory?> unpack(
    String path, {
    void Function(double)? onProgress,
  }) async {
    final lower = path.toLowerCase();
    final dir = Directory(p.dirname(path));
    final outDir = Directory(
      p.join(
        dir.path,
        p.basenameWithoutExtension(path).replaceAll(RegExp(r'\.\d+$'), ''),
      ),
    );
    if (lower.endsWith('.zip')) {
      // decode + extract on a worker isolate so big archives don't jank the UI
      final port = ReceivePort();
      final iso = await Isolate.spawn(_unpackZipWorker, (
        port.sendPort,
        path,
        outDir.path,
      ));
      await for (final m in port) {
        if (m is double) {
          onProgress?.call(m);
        } else if (m is String) {
          port.close();
          iso.kill();
          if (m == 'done') return outDir;
          throw StateError(m);
        }
      }
      iso.kill();
      return null;
    }

    if (lower.endsWith('.rar') ||
        lower.endsWith('.7z') ||
        lower.endsWith('.001')) {
      if (Platform.isAndroid) {
        final port = ReceivePort();
        final iso = await Isolate.spawn(_unpackKoniWorker, (
          port.sendPort,
          path,
          outDir.path,
        ));
        await for (final m in port) {
          if (m is double) {
            onProgress?.call(m);
          } else if (m is String) {
            port.close();
            iso.kill();
            if (m == 'done') return outDir;
            throw StateError(m);
          }
        }
        iso.kill();
        return null;
      }
      final unrar = await Tools.instance.unrar();
      final seven = await Tools.instance.sevenZip();
      final tool = unrar ?? seven;
      if (tool == null) throw StateError('no unpacker (unrar/7z) found');
      dlog('unpack $path -> ${outDir.path} via $tool');
      await outDir.create(recursive: true);
      final args = tool == seven
          ? ['x', path, '-o${outDir.path}', '-y']
          : [
              'x',
              '-o+',
              path,
              '${outDir.path}${Platform.isWindows ? r'\' : '/'}',
            ];
      final r = await Process.run(tool, args);
      if (r.exitCode != 0) {
        dlog('unpack failed ($tool): ${r.stderr}');
        throw StateError('unpack failed: ${r.stderr}');
      }
      return outDir;
    }
    if (lower.endsWith('.apk')) return outDir;
    throw StateError('Invalid archive type: $path (supported: rar, 7z, zip)');
  }

  static Future<void> _unpackKoniWorker((SendPort, String, String) args) async {
    final (send, path, outDirPath) = args;
    try {
      await extractArchiveWithDart(
        path,
        outDirPath,
        onProgress: (value) => send.send(value),
      );
      send.send('done');
    } catch (e) {
      send.send('archive unpack failed: $e');
    }
  }

  static void _unpackZipWorker((SendPort, String, String) args) {
    final (send, path, outDirPath) = args;
    final input = InputFileStream(path);
    try {
      final ar = ZipDecoder().decodeStream(input);
      Directory(outDirPath).createSync(recursive: true);
      var done = 0;
      for (final f in ar) {
        final target = archiveTarget(outDirPath, f.name);
        // some archives flag directory entries as files; the trailing
        // slash is the reliable check
        if (f.isFile && !f.name.endsWith('/')) {
          File(target).parent.createSync(recursive: true);
          final output = OutputFileStream(target);
          f.writeContent(output, freeMemory: false);
          output.closeSync();
        } else {
          Directory(target).createSync(recursive: true);
        }
        send.send(++done / ar.length);
      }
      send.send('done');
    } catch (e) {
      send.send('zip unpack failed: $e');
    } finally {
      input.closeSync();
    }
  }
}
