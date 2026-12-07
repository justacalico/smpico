import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import 'log.dart';

enum TorBoxOutcome {
  ok,
  unsupported,
  notCached,
  keyUnusable,
  rateLimited,
  other,
}

enum TorBoxStage { ready, fetching, stalled, failed }

class TorBoxResult<T> {
  final TorBoxOutcome outcome;
  final T? data;
  final String? errorCode;
  final String? detail;
  final DateTime? retryAt;

  const TorBoxResult({
    required this.outcome,
    this.data,
    this.errorCode,
    this.detail,
    this.retryAt,
  });

  bool get isOk => outcome == TorBoxOutcome.ok;
}

class TorBoxHoster {
  final int id;
  final String name;
  final bool status;
  final RegExp? regex;

  const TorBoxHoster({
    required this.id,
    required this.name,
    required this.status,
    required this.regex,
  });
}

class TorBoxFile {
  final int id;
  final String name;
  final String shortName;
  final int size;

  const TorBoxFile({
    required this.id,
    required this.name,
    required this.shortName,
    required this.size,
  });

  String get displayName {
    if (shortName.isNotEmpty) return p.basename(shortName);
    if (name.isNotEmpty) return p.basename(name);
    return '';
  }
}

class TorBoxWebStatus {
  final int id;
  final String? name;
  final TorBoxStage stage;
  final double progress;
  final int speed;
  final int eta;
  final String downloadState;
  final String? errorText;
  final List<TorBoxFile> files;

  const TorBoxWebStatus({
    required this.id,
    required this.name,
    required this.stage,
    required this.progress,
    required this.speed,
    required this.eta,
    required this.downloadState,
    required this.errorText,
    required this.files,
  });

  bool get isMultiFile => files.length > 1;

  int get primaryFileId => files.isNotEmpty ? files.first.id : 0;

  String? get fileName {
    if (files.length == 1) {
      final n = files.first.displayName;
      if (n.isNotEmpty) return n;
    }
    if (name != null && name!.trim().isNotEmpty) {
      return p.basename(name!.trim());
    }
    return null;
  }
}

class TorBoxAccount {
  final int plan;
  final bool isSubscribed;

  const TorBoxAccount({required this.plan, required this.isSubscribed});

  String get planName => switch (plan) {
    0 => 'Free',
    1 => 'Essential',
    2 => 'Pro',
    3 => 'Standard',
    _ => 'Plan $plan',
  };
}

class TorBoxClient {
  static const String defaultBaseUrl = 'https://api.torbox.app/v1/api/';
  static const Duration _hostersTtl = Duration(minutes: 10);

  TorBoxClient({
    String baseUrl = defaultBaseUrl,
    Dio? dio,
    DateTime Function()? clock,
  }) : _baseUrl = baseUrl.endsWith('/') ? baseUrl : '$baseUrl/',
       _clock = clock ?? DateTime.now,
       _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 20),
               receiveTimeout: const Duration(seconds: 30),
             ),
           );

  final String _baseUrl;
  final Dio _dio;
  final DateTime Function() _clock;

  List<TorBoxHoster>? _hosters;
  DateTime? _hostersFetchedAt;
  final Map<String, bool> _cacheStatus = {};
  String? _rejectedKey;
  DateTime? _cooldownUntil;

  /// Clear any session key-rejection pause if [apiKey] differs from the
  /// previously rejected key. Returns true if a rejection was cleared.
  bool syncKey(String apiKey) {
    if (_rejectedKey != null && _rejectedKey != apiKey) {
      _rejectedKey = null;
      return true;
    }
    return false;
  }

  /// Whether [apiKey] has been rejected during this session.
  bool isKeyRejected(String apiKey) {
    syncKey(apiKey);
    return _rejectedKey != null && _rejectedKey == apiKey;
  }

  /// Active rate-limit cooldown timestamp, or null if not currently rate-limited.
  DateTime? get rateLimitCooldownUntil {
    if (_cooldownUntil != null && !_clock().isBefore(_cooldownUntil!)) {
      _cooldownUntil = null;
    }
    return _cooldownUntil;
  }

  /// Whether TorBox is currently paused for this session (rejected key or
  /// active rate-limit cooldown).
  bool isPausedForKey(String apiKey) =>
      isKeyRejected(apiKey) || rateLimitCooldownUntil != null;

  /// Pause TorBox for this session until the key changes.
  void recordKeyUnusable(String apiKey) {
    _rejectedKey = apiKey;
  }

  /// Pause TorBox quietly until [retryAt] (or 15 minutes from now by default).
  void recordRateLimited({DateTime? retryAt}) {
    _cooldownUntil = retryAt ?? _clock().add(const Duration(minutes: 15));
  }

  /// Lowercase hex MD5 of the original link string, matching TorBox's cache key.
  static String linkHash(String url) =>
      md5.convert(utf8.encode(url)).toString().toLowerCase();

  /// Whether [url] is known to be a TorBox cache hit in this session.
  bool isCached(String url) => _cacheStatus[url] == true;

  /// All original links known to be TorBox cache hits in this session.
  Set<String> get cachedUrls => {
    for (final e in _cacheStatus.entries)
      if (e.value) e.key,
  };

  /// Redact sensitive values (API key, TorBox CDN download link, token query params)
  /// before logging or surfacing an error.
  static String redact(
    String text, {
    String? apiKey,
    String? downloadUrl,
  }) {
    var out = text;
    if (downloadUrl != null && downloadUrl.isNotEmpty) {
      out = out.replaceAll(downloadUrl, '[redacted-torbox-url]');
    }
    if (apiKey != null && apiKey.isNotEmpty) {
      out = out.replaceAll(apiKey, '[redacted-key]');
      final encoded = Uri.encodeQueryComponent(apiKey);
      if (encoded != apiKey) {
        out = out.replaceAll(encoded, '[redacted-key]');
      }
    }
    out = out.replaceAll(
      RegExp(r'([?&]token=)[^&\s]+'),
      r'$1[redacted-key]',
    );
    return out;
  }

  Future<List<TorBoxHoster>> getHosters({bool forceRefresh = false}) async {
    final now = _clock();
    if (!forceRefresh &&
        _hosters != null &&
        _hostersFetchedAt != null &&
        now.difference(_hostersFetchedAt!) < _hostersTtl) {
      return _hosters!;
    }
    try {
      final res = await _dio.get<dynamic>(
        '${_baseUrl}webdl/hosters',
        options: Options(validateStatus: (_) => true),
      );
      final body = res.data;
      if (body is Map && body['success'] == true && body['data'] is List) {
        final list = <TorBoxHoster>[];
        for (final raw in (body['data'] as List).whereType<Map>()) {
          RegExp? rx;
          final pattern = raw['regex'];
          if (pattern is String && pattern.isNotEmpty) {
            try {
              rx = RegExp(pattern, caseSensitive: false);
            } catch (_) {
              rx = null;
            }
          }
          list.add(
            TorBoxHoster(
              id: (raw['id'] as num?)?.toInt() ?? 0,
              name: '${raw['name'] ?? ''}',
              status: raw['status'] == true,
              regex: rx,
            ),
          );
        }
        _hosters = list;
        _hostersFetchedAt = now;
        return list;
      }
    } catch (e) {
      dlog('torbox hosters fetch failed: ${redact('$e')}');
    }
    return _hosters ?? const [];
  }

  Future<bool> isSupported(String url) async {
    final hosters = await getHosters();
    return _matchesLiveHoster(url, hosters);
  }

  bool _matchesLiveHoster(String url, List<TorBoxHoster> hosters) {
    for (final h in hosters) {
      if (!h.status || h.regex == null) continue;
      if (h.regex!.hasMatch(url)) return true;
    }
    return false;
  }

  /// Batched cache check for [urls] matching a live TorBox hoster.
  /// Results are kept in memory for the session so repeated checks avoid
  /// redundant network requests.
  Future<TorBoxResult<Set<String>>> checkCached(
    Iterable<String> urls, {
    required String apiKey,
  }) async {
    final unique = <String>{
      for (final u in urls)
        if (u.isNotEmpty) u,
    };
    if (unique.isEmpty) {
      return const TorBoxResult(outcome: TorBoxOutcome.ok, data: <String>{});
    }

    if (isKeyRejected(apiKey)) {
      return const TorBoxResult(outcome: TorBoxOutcome.keyUnusable);
    }
    final cooldown = rateLimitCooldownUntil;
    if (cooldown != null) {
      return TorBoxResult(
        outcome: TorBoxOutcome.rateLimited,
        retryAt: cooldown,
      );
    }

    final hosters = await getHosters();
    final supported = [
      for (final u in unique)
        if (_matchesLiveHoster(u, hosters)) u,
    ];
    if (supported.isEmpty) {
      return const TorBoxResult(outcome: TorBoxOutcome.ok, data: <String>{});
    }

    final toQuery = [
      for (final u in supported)
        if (!_cacheStatus.containsKey(u)) u,
    ];
    if (toQuery.isEmpty) {
      return TorBoxResult(
        outcome: TorBoxOutcome.ok,
        data: {
          for (final u in supported)
            if (_cacheStatus[u] == true) u,
        },
      );
    }

    final hashes = [for (final u in toQuery) linkHash(u)];
    try {
      final res = await _dio.get<dynamic>(
        '${_baseUrl}webdl/checkcached',
        queryParameters: {
          'hash': hashes.join(','),
          'format': 'list',
          'list_files': 'false',
        },
        options: Options(
          headers: {'Authorization': 'Bearer $apiKey'},
          validateStatus: (_) => true,
        ),
      );
      final parsed = _parseEnvelope<Set<String>>(res, (data) {
        final out = <String>{};
        if (data is List) {
          for (final item in data.whereType<Map>()) {
            final h = item['hash'];
            if (h is String && h.isNotEmpty) {
              out.add(h.toLowerCase());
            }
          }
        } else if (data is Map) {
          for (final k in data.keys) {
            if (k is String && k.isNotEmpty) {
              out.add(k.toLowerCase());
            }
          }
        }
        return out;
      });
      if (!parsed.isOk) {
        if (parsed.outcome == TorBoxOutcome.keyUnusable) {
          recordKeyUnusable(apiKey);
        } else if (parsed.outcome == TorBoxOutcome.rateLimited) {
          recordRateLimited(retryAt: parsed.retryAt);
        }
        return TorBoxResult<Set<String>>(
          outcome: parsed.outcome,
          errorCode: parsed.errorCode,
          detail: parsed.detail,
          retryAt: parsed.retryAt,
        );
      }

      final cachedHashes = parsed.data ?? const <String>{};
      for (final u in toQuery) {
        _cacheStatus[u] = cachedHashes.contains(linkHash(u));
      }
      return TorBoxResult(
        outcome: TorBoxOutcome.ok,
        data: {
          for (final u in supported)
            if (_cacheStatus[u] == true) u,
        },
      );
    } catch (e) {
      return TorBoxResult(
        outcome: TorBoxOutcome.other,
        detail: redact('$e', apiKey: apiKey),
      );
    }
  }

  Future<TorBoxResult<int>> createWebDownload(
    String url, {
    required String apiKey,
    bool addOnlyIfCached = true,
  }) async {
    try {
      final res = await _dio.post<dynamic>(
        '${_baseUrl}webdl/createwebdownload',
        data: {
          'link': url,
          if (addOnlyIfCached) 'add_only_if_cached': 'true',
        },
        options: Options(
          contentType: Headers.formUrlEncodedContentType,
          headers: {'Authorization': 'Bearer $apiKey'},
          validateStatus: (_) => true,
        ),
      );
      final parsed = _parseEnvelope<int>(res, (data) {
        if (data is Map && data['webdownload_id'] is num) {
          return (data['webdownload_id'] as num).toInt();
        }
        return null;
      });
      return parsed;
    } catch (e) {
      return TorBoxResult(
        outcome: TorBoxOutcome.other,
        detail: redact('$e', apiKey: apiKey),
      );
    }
  }

  Future<TorBoxResult<TorBoxWebStatus>> getStatus(
    int webId, {
    required String apiKey,
    bool bypassCache = true,
  }) async {
    try {
      final res = await _dio.get<dynamic>(
        '${_baseUrl}webdl/mylist',
        queryParameters: {
          'id': webId,
          if (bypassCache) 'bypass_cache': 'true',
        },
        options: Options(
          headers: {'Authorization': 'Bearer $apiKey'},
          validateStatus: (_) => true,
        ),
      );
      return _parseEnvelope<TorBoxWebStatus>(res, (data) {
        Map? item;
        if (data is Map) {
          item = data;
        } else if (data is List && data.isNotEmpty && data.first is Map) {
          item = data.first as Map;
        }
        if (item == null) return null;
        return _parseWebStatus(item);
      });
    } catch (e) {
      return TorBoxResult(
        outcome: TorBoxOutcome.other,
        detail: redact('$e', apiKey: apiKey),
      );
    }
  }

  Future<TorBoxResult<String>> requestDownloadLink(
    int webId, {
    required String apiKey,
    int fileId = 0,
  }) async {
    try {
      final res = await _dio.get<dynamic>(
        '${_baseUrl}webdl/requestdl',
        queryParameters: {
          'token': apiKey,
          'web_id': webId,
          'file_id': fileId,
        },
        options: Options(validateStatus: (_) => true),
      );
      return _parseEnvelope<String>(res, (data) {
        if (data is String && data.isNotEmpty) return data;
        return null;
      });
    } catch (e) {
      return TorBoxResult(
        outcome: TorBoxOutcome.other,
        detail: redact('$e', apiKey: apiKey),
      );
    }
  }

  Future<TorBoxResult<void>> deleteWebDownload(
    int webId, {
    required String apiKey,
  }) async {
    try {
      final res = await _dio.post<dynamic>(
        '${_baseUrl}webdl/controlwebdownload',
        data: {'webdl_id': webId, 'operation': 'delete'},
        options: Options(
          contentType: Headers.jsonContentType,
          headers: {'Authorization': 'Bearer $apiKey'},
          validateStatus: (_) => true,
        ),
      );
      return _parseEnvelope<void>(res, (_) {});
    } catch (e) {
      return TorBoxResult(
        outcome: TorBoxOutcome.other,
        detail: redact('$e', apiKey: apiKey),
      );
    }
  }

  Future<TorBoxResult<TorBoxAccount>> checkKey({required String apiKey}) async {
    try {
      final res = await _dio.get<dynamic>(
        '${_baseUrl}user/me',
        options: Options(
          headers: {'Authorization': 'Bearer $apiKey'},
          validateStatus: (_) => true,
        ),
      );
      return _parseEnvelope<TorBoxAccount>(res, (data) {
        if (data is Map) {
          return TorBoxAccount(
            plan: (data['plan'] as num?)?.toInt() ?? 0,
            isSubscribed: data['is_subscribed'] == true,
          );
        }
        return null;
      });
    } catch (e) {
      return TorBoxResult(
        outcome: TorBoxOutcome.other,
        detail: redact('$e', apiKey: apiKey),
      );
    }
  }

  TorBoxWebStatus _parseWebStatus(Map item) {
    final files = <TorBoxFile>[];
    if (item['files'] is List) {
      for (final f in (item['files'] as List).whereType<Map>()) {
        files.add(
          TorBoxFile(
            id: (f['id'] as num?)?.toInt() ?? 0,
            name: '${f['name'] ?? ''}',
            shortName: '${f['short_name'] ?? ''}',
            size: (f['size'] as num?)?.toInt() ?? 0,
          ),
        );
      }
    }

    final downloadFinished = item['download_finished'] == true;
    final downloadPresent = item['download_present'] == true;
    final downloadState = '${item['download_state'] ?? ''}';
    final rawError = item['error'];
    final errorText =
        rawError is String && rawError.trim().isNotEmpty ? rawError.trim() : null;

    final stateLower = downloadState.toLowerCase();
    final TorBoxStage stage;
    if (errorText != null ||
        (downloadFinished && !downloadPresent) ||
        stateLower.contains('failed')) {
      stage = TorBoxStage.failed;
    } else if (downloadFinished && downloadPresent) {
      stage = TorBoxStage.ready;
    } else if (stateLower.contains('stalled')) {
      stage = TorBoxStage.stalled;
    } else {
      stage = TorBoxStage.fetching;
    }

    return TorBoxWebStatus(
      id: (item['id'] as num?)?.toInt() ?? 0,
      name: item['name'] as String?,
      stage: stage,
      progress: (item['progress'] as num?)?.toDouble() ?? 0,
      speed: (item['download_speed'] as num?)?.toInt() ?? 0,
      eta: (item['eta'] as num?)?.toInt() ?? 0,
      downloadState: downloadState,
      errorText: errorText,
      files: files,
    );
  }

  TorBoxResult<T> _parseEnvelope<T>(
    Response<dynamic> res,
    T? Function(dynamic data) extract,
  ) {
    final body = res.data;
    if (body is! Map) {
      return TorBoxResult(
        outcome: TorBoxOutcome.other,
        detail: 'HTTP ${res.statusCode ?? 0}',
      );
    }

    final success = body['success'] == true;
    final errorCode = body['error'] is String && (body['error'] as String).isNotEmpty
        ? body['error'] as String
        : null;
    final detail = body['detail'] is String && (body['detail'] as String).isNotEmpty
        ? body['detail'] as String
        : null;

    if (success && errorCode == null) {
      final extracted = extract(body['data']);
      if (extracted != null || null is T) {
        return TorBoxResult<T>(
          outcome: TorBoxOutcome.ok,
          data: extracted,
          detail: detail,
        );
      }
      return TorBoxResult<T>(
        outcome: TorBoxOutcome.other,
        detail: detail ?? 'Unexpected empty TorBox response',
      );
    }

    final outcome = _mapErrorOutcome(errorCode);
    final retryAt = outcome == TorBoxOutcome.rateLimited
        ? _extractRetryAt(res, body['data'])
        : null;
    return TorBoxResult<T>(
      outcome: outcome,
      errorCode: errorCode,
      detail: detail ?? errorCode ?? 'HTTP ${res.statusCode ?? 0}',
      retryAt: retryAt,
    );
  }

  static TorBoxOutcome _mapErrorOutcome(String? code) => switch (code) {
    'UNSUPPORTED_SITE' => TorBoxOutcome.unsupported,
    'DOWNLOAD_NOT_CACHED' => TorBoxOutcome.notCached,
    'BAD_TOKEN' ||
    'AUTH_ERROR' ||
    'PLAN_RESTRICTED_FEATURE' ||
    'NO_AUTH' => TorBoxOutcome.keyUnusable,
    'RATE_LIMIT_EXCEEDED' ||
    'ACTIVE_LIMIT' ||
    'DOWNLOAD_LIMIT_REACHED' ||
    'MONTHLY_LIMIT' ||
    'COOLDOWN_LIMIT' ||
    'DAILY_BANDWIDTH_LIMIT_EXCEEDED' => TorBoxOutcome.rateLimited,
    _ => TorBoxOutcome.other,
  };

  DateTime? _extractRetryAt(Response<dynamic> res, dynamic data) {
    final now = _clock();
    if (data is Map) {
      final cooldown = data['cooldown_until'];
      if (cooldown is String && cooldown.isNotEmpty) {
        final parsed = DateTime.tryParse(cooldown);
        if (parsed != null) return parsed;
      } else if (cooldown is num) {
        return DateTime.fromMillisecondsSinceEpoch(
          (cooldown.toInt()) * 1000,
          isUtc: true,
        );
      }
    }
    final retryAfter = res.headers.value('retry-after');
    if (retryAfter != null && retryAfter.isNotEmpty) {
      final seconds = int.tryParse(retryAfter.trim());
      if (seconds != null) {
        return now.add(Duration(seconds: seconds));
      }
      try {
        return HttpDate.parse(retryAfter);
      } catch (_) {}
    }
    final reset = res.headers.value('x-ratelimit-reset');
    if (reset != null && reset.isNotEmpty) {
      final n = int.tryParse(reset.trim());
      if (n != null) {
        if (n > 1000000000) {
          return DateTime.fromMillisecondsSinceEpoch(n * 1000, isUtc: true);
        }
        return now.add(Duration(seconds: n));
      }
    }
    return null;
  }
}
