import 'dart:async';
import 'dart:convert';
import 'dart:io';

class RecordedRequest {
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String body;

  RecordedRequest({
    required this.method,
    required this.uri,
    required this.headers,
    required this.body,
  });

  String get path => uri.path;
  Map<String, String> get queryParameters => uri.queryParameters;
}

class FakeJsonResponse {
  final int statusCode;
  final Object? body;
  final Map<String, String> headers;

  const FakeJsonResponse({
    this.statusCode = 200,
    required this.body,
    this.headers = const {},
  });
}

typedef FakeApiHandler =
    FutureOr<FakeJsonResponse> Function(RecordedRequest request);

/// Local fake HTTP server playing three roles for downloader and TorBox tests:
/// - TorBox JSON API under `/v1/api/...`
/// - TorBox download servers under `/cdn/<name>`
/// - Original hoster under `/hoster/<name>`
class FakeTorBoxServer {
  FakeTorBoxServer._(this._server);

  final HttpServer _server;

  final List<RecordedRequest> requests = [];
  final Map<String, List<int>> originalFiles = {};
  final Map<String, List<int>> cdnFiles = {};

  /// Original-hoster file names that stall halfway: the first half is sent,
  /// then nothing until the completer completes, then the rest.
  final Map<String, Completer<void>> originalStalls = {};

  /// Original-hoster file names whose next N responses drop the connection
  /// halfway through the requested range (the value counts down).
  final Map<String, int> originalDrops = {};

  /// CDN file names whose response drops the connection halfway through.
  final Set<String> cdnTruncated = {};

  /// Toggleable HTTP `Range` support for `/hoster/...` and `/cdn/...`.
  bool rangeSupported = true;

  /// Optional per-endpoint API handlers keyed by path relative to `/v1/api/`,
  /// e.g. `'webdl/hosters'`, `'webdl/createwebdownload'`, `'user/me'`.
  final Map<String, FakeApiHandler> apiHandlers = {};

  int get port => _server.port;
  String get origin => 'http://127.0.0.1:$port';
  String get apiBase => '$origin/v1/api/';

  String originalFileUrl(String name) => '$origin/hoster/$name';
  String cdnFileUrl(String name) => '$origin/cdn/$name';

  /// Default regex matching this fake server's original-hoster URLs.
  String get hosterRegex => '^https?://127\\.0\\.0\\.1:$port/hoster(/|\$)';

  static Future<FakeTorBoxServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fake = FakeTorBoxServer._(server);
    unawaited(fake._serve());
    return fake;
  }

  Future<void> close() => _server.close(force: true);

  void clearRequests() => requests.clear();

  List<RecordedRequest> requestsTo(String pathSuffix) =>
      requests.where((r) => r.path.endsWith(pathSuffix)).toList();

  Future<void> _serve() async {
    // Handle requests concurrently, so one stalled response doesn't hold
    // up the client's reconnect behind it.
    await for (final req in _server) {
      unawaited(_handleSafely(req));
    }
  }

  Future<void> _handleSafely(HttpRequest req) async {
    try {
      await _handle(req);
    } catch (e) {
      try {
        req.response
          ..statusCode = HttpStatus.internalServerError
          ..write('fake server error: $e');
        await req.response.close();
      } catch (_) {
        // client already gone
      }
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final headers = <String, String>{};
    req.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    final body = await utf8.decoder.bind(req).join();
    final recorded = RecordedRequest(
      method: req.method,
      uri: req.uri,
      headers: headers,
      body: body,
    );
    requests.add(recorded);

    final path = req.uri.path;
    if (path.startsWith('/hoster/')) {
      final name = Uri.decodeComponent(path.substring('/hoster/'.length));
      final stall = originalStalls[name];
      if (stall != null && originalFiles[name] != null) {
        await _serveStalled(req, originalFiles[name]!, stall.future);
        return;
      }
      final drops = originalDrops[name] ?? 0;
      if (drops > 0 && originalFiles[name] != null) {
        originalDrops[name] = drops - 1;
        await _serveDropped(req, originalFiles[name]!, headers['range']);
        return;
      }
      await _serveFile(req, originalFiles[name], headers['range']);
      return;
    }
    if (path.startsWith('/cdn/')) {
      final name = Uri.decodeComponent(path.substring('/cdn/'.length));
      if (cdnTruncated.contains(name) && cdnFiles[name] != null) {
        await _serveTruncated(req, cdnFiles[name]!);
        return;
      }
      await _serveFile(req, cdnFiles[name], headers['range']);
      return;
    }
    if (path.startsWith('/v1/api/')) {
      final endpoint = path.substring('/v1/api/'.length);
      await _serveApi(req, endpoint, recorded);
      return;
    }

    req.response.statusCode = HttpStatus.notFound;
    await req.response.close();
  }

  /// Send half of [bytes], wait for [resume], then send the rest.
  Future<void> _serveStalled(
    HttpRequest req,
    List<int> bytes,
    Future<void> resume,
  ) async {
    final res = req.response;
    res.statusCode = HttpStatus.ok;
    res.headers.contentLength = bytes.length;
    final half = bytes.length ~/ 2;
    res.add(bytes.sublist(0, half));
    await res.flush();
    await resume;
    res.add(bytes.sublist(half));
    await res.close();
  }

  /// Send headers for the full file, half its bytes, then drop the socket.
  Future<void> _serveTruncated(HttpRequest req, List<int> bytes) async {
    final res = req.response;
    res.statusCode = HttpStatus.ok;
    res.headers.contentLength = bytes.length;
    final socket = await res.detachSocket();
    socket.add(bytes.sublist(0, bytes.length ~/ 2));
    await socket.flush();
    socket.destroy();
  }

  /// Answer [range] (or the whole file) with correct headers, send half the
  /// body, then drop the socket.
  Future<void> _serveDropped(
    HttpRequest req,
    List<int> bytes,
    String? range,
  ) async {
    final res = req.response;
    final m = RegExp(r'^bytes=(\d+)-').firstMatch(range ?? '');
    final start = m != null ? int.parse(m.group(1)!) : 0;
    final slice = bytes.sublist(start);
    if (m != null) {
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${bytes.length - 1}/${bytes.length}',
      );
    } else {
      res.statusCode = HttpStatus.ok;
    }
    res.headers.contentLength = slice.length;
    final socket = await res.detachSocket();
    socket.add(slice.sublist(0, slice.length ~/ 2));
    await socket.flush();
    socket.destroy();
  }

  Future<void> _serveFile(
    HttpRequest req,
    List<int>? bytes,
    String? rangeHeader,
  ) async {
    final res = req.response;
    if (bytes == null) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }

    if (rangeSupported) {
      res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    }

    if (rangeSupported && rangeHeader != null) {
      final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(rangeHeader);
      if (match != null) {
        final start = int.parse(match.group(1)!);
        final endStr = match.group(2)!;
        final end = endStr.isEmpty
            ? bytes.length - 1
            : int.parse(endStr).clamp(0, bytes.length - 1);
        if (start >= bytes.length || start > end) {
          res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          res.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes */${bytes.length}',
          );
          await res.close();
          return;
        }
        final slice = bytes.sublist(start, end + 1);
        res.statusCode = HttpStatus.partialContent;
        res.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${bytes.length}',
        );
        res.headers.contentLength = slice.length;
        res.add(slice);
        await res.close();
        return;
      }
    }

    res.statusCode = HttpStatus.ok;
    res.headers.contentLength = bytes.length;
    res.add(bytes);
    await res.close();
  }

  Future<void> _serveApi(
    HttpRequest req,
    String endpoint,
    RecordedRequest recorded,
  ) async {
    final handler = apiHandlers[endpoint];
    final FakeJsonResponse response;
    if (handler != null) {
      response = await handler(recorded);
    } else {
      response = _defaultApiResponse(endpoint);
    }

    final res = req.response;
    res.statusCode = response.statusCode;
    res.headers.contentType = ContentType.json;
    response.headers.forEach(res.headers.set);
    res.write(jsonEncode(response.body));
    await res.close();
  }

  FakeJsonResponse _defaultApiResponse(String endpoint) {
    switch (endpoint) {
      case 'webdl/hosters':
        return FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'Hosters fetched successfully.',
            'data': [
              {
                'id': 1,
                'name': 'Fake Hoster',
                'domains': ['127.0.0.1'],
                'url': origin,
                'status': true,
                'type': 'hoster',
                'note': null,
                'regex': hosterRegex,
              },
            ],
          },
        );
      case 'user/me':
        return const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'User fetched successfully.',
            'data': {
              'plan': 1,
              'is_subscribed': true,
            },
          },
        );
      case 'webdl/checkcached':
        return const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'Web download cache checked successfully.',
            'data': <Object>[],
          },
        );
      case 'webdl/controlwebdownload':
        return const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'Web download deleted.',
            'data': null,
          },
        );
      default:
        return FakeJsonResponse(
          statusCode: HttpStatus.notFound,
          body: {
            'success': false,
            'error': 'NOT_FOUND',
            'detail': 'No fake handler for $endpoint',
            'data': null,
          },
        );
    }
  }
}
