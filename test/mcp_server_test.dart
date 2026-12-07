import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smpico/core/downloads.dart';
import 'package:smpico/core/mcp_server.dart';
import 'package:smpico/settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpClient http;
  late String base;
  HttpOverrides? previousOverrides;

  Future<HttpClientResponse> post(Object? body) async {
    final req = await http.postUrl(Uri.parse(base));
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(body));
    return req.close();
  }

  setUpAll(() async {
    // flutter_test installs a mock HttpClient that 400s everything
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    await Settings.instance.init();
    await McpServer.instance.start();
    http = HttpClient();
    base = McpServer.instance.url;
  });

  tearDownAll(() async {
    http.close();
    await McpServer.instance.stop();
    HttpOverrides.global = previousOverrides;
  });

  test('initialize returns server info and a session id', () async {
    final res = await post({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'initialize',
      'params': {
        'protocolVersion': '2025-03-26',
        'capabilities': {},
        'clientInfo': {'name': 'test', 'version': '0'},
      },
    });
    expect(res.statusCode, 200);
    expect(res.headers.value('mcp-session-id'), isNotNull);
    final body = jsonDecode(await res.transform(utf8.decoder).join());
    expect(body['result']['serverInfo']['name'], 'smpico');
  });

  test('notifications get a bare 202', () async {
    final res = await post({
      'jsonrpc': '2.0',
      'method': 'notifications/initialized',
    });
    expect(res.statusCode, 202);
    await res.drain<void>();
  });

  test('tools/list exposes the tool set', () async {
    final res = await post({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'});
    final body = jsonDecode(await res.transform(utf8.decoder).join()) as Map;
    final tools = body['result']['tools'] as List;
    final names = tools.map((t) => t['name']).toSet();
    for (final n in [
      'device_status',
      'catalog_search',
      'game_download',
      'install_local',
      'adb_shell',
    ]) {
      expect(names, contains(n));
    }
  });

  test('tools/call returns a content envelope, errors flagged', () async {
    final res = await post({
      'jsonrpc': '2.0',
      'id': 3,
      'method': 'tools/call',
      'params': {'name': 'no_such_tool', 'arguments': {}},
    });
    final body = jsonDecode(await res.transform(utf8.decoder).join()) as Map;
    expect(body['result']['isError'], true);
    expect(body['result']['content'][0]['type'], 'text');
  });

  Future<int> raw({
    Map<String, String> headers = const {},
    ContentType? type,
  }) async {
    final req = await http.postUrl(Uri.parse(base));
    req.headers.contentType = type ?? ContentType.json;
    headers.forEach(req.headers.set);
    req.write(jsonEncode({'jsonrpc': '2.0', 'id': 9, 'method': 'ping'}));
    final res = await req.close();
    await res.drain<void>();
    return res.statusCode;
  }

  test('same-origin browser requests are allowed', () async {
    expect(
      await raw(
        headers: {'origin': 'http://127.0.0.1:${McpServer.instance.port}'},
      ),
      200,
    );
  });

  test('foreign Origin is rejected', () async {
    expect(await raw(headers: {'origin': 'https://evil.example'}), 403);
  });

  test('DNS-rebinding Host is rejected', () async {
    expect(
      await raw(headers: {'host': 'evil.example:${McpServer.instance.port}'}),
      403,
    );
  });

  test('non-JSON content type is rejected', () async {
    expect(await raw(type: ContentType.text), 415);
  });

  test('downloads_list reports source for every job and torbox object during TorBox fetch', () async {
    final origJob = DownloadJob(
      'mcp-orig-1',
      'Original Game',
      'https://example.com/orig.zip',
      'direct',
      Directory.systemTemp,
    )
      ..state = DownloadState.downloading
      ..source = 'original'
      ..progress = 0.5;

    final fetchJob = DownloadJob(
      'mcp-tb-2',
      'TorBox Game',
      'https://example.com/tb.zip',
      'gdrive',
      Directory.systemTemp,
    )
      ..state = DownloadState.torboxFetching
      ..source = 'torbox'
      ..torboxStage = 'stalled'
      ..torboxProgress = 0.35
      ..torboxSpeed = 512000
      ..torboxEta = 90;

    Downloads.instance.jobs.addAll([origJob, fetchJob]);
    try {
      final res = await post({
        'jsonrpc': '2.0',
        'id': 20,
        'method': 'tools/call',
        'params': {'name': 'downloads_list', 'arguments': {}},
      });
      expect(res.statusCode, 200);
      final body = jsonDecode(await res.transform(utf8.decoder).join()) as Map;
      final payload =
          jsonDecode(body['result']['content'][0]['text'] as String) as Map;
      final jobs = (payload['jobs'] as List).cast<Map>();

      final jOrig = jobs.firstWhere((j) => j['id'] == 'mcp-orig-1');
      expect(jOrig['source'], 'original');
      expect(jOrig.containsKey('torbox'), isFalse);

      final jTb = jobs.firstWhere((j) => j['id'] == 'mcp-tb-2');
      expect(jTb['source'], 'torbox');
      expect(jTb['state'], 'torbox_fetching');
      expect(jTb['torbox'], {
        'stage': 'stalled',
        'progress': 0.35,
        'speed': 512000,
        'eta': 90,
      });
    } finally {
      Downloads.instance.jobs.remove(origJob);
      Downloads.instance.jobs.remove(fetchJob);
    }
  });
}
