import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smpico/core/downloads.dart';
import 'package:smpico/core/installer.dart';
import 'package:smpico/core/torbox.dart';
import 'package:smpico/settings.dart';

import 'helpers/fake_torbox_server.dart';

Future<void> waitForTerminalState(
  DownloadJob job, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  if (job.state == 'done' || job.state == 'failed') return;
  final completer = Completer<void>();
  void listener() {
    if (job.state == 'done' || job.state == 'failed') {
      if (!completer.isCompleted) completer.complete();
    }
  }

  job.addListener(listener);
  try {
    await completer.future.timeout(timeout);
  } finally {
    job.removeListener(listener);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  HttpOverrides? previousOverrides;
  late FakeTorBoxServer server;
  late Directory tmp;

  setUpAll(() async {
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    await Settings.instance.init();
  });

  tearDownAll(() {
    HttpOverrides.global = previousOverrides;
  });

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('smpico_dl_test_');
    server = await FakeTorBoxServer.start();
    await Settings.instance.set('torbox_api_key', '');
    await Settings.instance.set('torbox_enabled', true);
  });

  tearDown(() async {
    await server.close();
    if (await tmp.exists()) {
      await tmp.delete(recursive: true);
    }
  });

  test(
    'downloads a file from the fake original hoster into a temp folder',
    () async {
      final payload = utf8.encode('hello from fake original hoster');
      server.originalFiles['sample-game.zip'] = payload;

      final downloads = Downloads(
        downloadsDir: tmp,
        dio: Dio(BaseOptions(connectTimeout: const Duration(seconds: 5))),
      );

      final job = await downloads.enqueue(
        title: 'Sample Game',
        url: server.originalFileUrl('sample-game.zip'),
        kind: 'direct',
      );
      await waitForTerminalState(job);

      expect(job.state, 'done');
      expect(job.fileName, 'sample-game.zip');
      expect(job.outPath, p.join(tmp.path, 'sample-game.zip'));

      final outFile = File(job.outPath!);
      expect(await outFile.exists(), isTrue);
      expect(await outFile.readAsBytes(), payload);

      // downloads.json lives in tmp, never the user's real downloads folder
      expect(await File(p.join(tmp.path, 'downloads.json')).exists(), isTrue);
      expect(server.requestsTo('/hoster/sample-game.zip'), hasLength(1));
    },
  );

  test(
    'resumes partial download with Range when supported, and restarts when unsupported',
    () async {
      final payload = List<int>.generate(64, (i) => i);
      server.originalFiles['resumable.bin'] = payload;

      // 1. With Range support enabled, pre-seed half the .part file
      final partFile = File(p.join(tmp.path, 'resumable.bin.part'));
      await partFile.writeAsBytes(payload.sublist(0, 20));

      final downloads = Downloads(downloadsDir: tmp);
      await File(p.join(tmp.path, 'downloads.json')).writeAsString(
        jsonEncode([
          {
            'id': '1',
            'title': 'Resumable',
            'url': server.originalFileUrl('resumable.bin'),
            'kind': 'direct',
            'fileName': 'resumable.bin',
          },
        ]),
      );

      await downloads.init();
      expect(downloads.jobs, hasLength(1));
      await waitForTerminalState(downloads.jobs.first);

      expect(downloads.jobs.first.state, 'done');
      expect(
        await File(p.join(tmp.path, 'resumable.bin')).readAsBytes(),
        payload,
      );
      expect(
        server.requestsTo('/hoster/resumable.bin').single.headers['range'],
        'bytes=20-',
      );

      // 2. With Range support toggled off, server returns 200 and full bytes
      server.rangeSupported = false;
      server.clearRequests();
      server.originalFiles['no-range.bin'] = payload;
      await File(
        p.join(tmp.path, 'no-range.bin.part'),
      ).writeAsBytes(payload.sublist(0, 10));

      final downloads2 = Downloads(downloadsDir: tmp);
      await File(p.join(tmp.path, 'downloads.json')).writeAsString(
        jsonEncode([
          {
            'id': '2',
            'title': 'No Range',
            'url': server.originalFileUrl('no-range.bin'),
            'kind': 'direct',
            'fileName': 'no-range.bin',
          },
        ]),
      );
      await downloads2.init();
      await waitForTerminalState(downloads2.jobs.first);

      expect(downloads2.jobs.first.state, 'done');
      expect(
        await File(p.join(tmp.path, 'no-range.bin')).readAsBytes(),
        payload,
      );
    },
  );

  test(
    'fake server serves TorBox hosters matching its own address and records requests',
    () async {
      final dio = Dio();
      final res = await dio.get<Map<String, dynamic>>(
        '${server.apiBase}webdl/hosters',
      );
      expect(res.statusCode, 200);
      expect(res.data?['success'], isTrue);
      final hosters = (res.data?['data'] as List).cast<Map<String, dynamic>>();
      expect(hosters, isNotEmpty);

      final regex = RegExp(hosters.first['regex'] as String);
      expect(regex.hasMatch(server.originalFileUrl('game.zip')), isTrue);
      expect(regex.hasMatch('https://example.com/game.zip'), isFalse);
      expect(server.requestsTo('/v1/api/webdl/hosters'), hasLength(1));
    },
  );

  group('TorBox cache hits', () {
    test('no key: no TorBox traffic and original link is used', () async {
      final payload = utf8.encode('from-original-no-key');
      server.originalFiles['game.zip'] = payload;

      final downloads = Downloads(
        downloadsDir: tmp,
        torbox: TorBoxClient(baseUrl: server.apiBase),
      );
      final job = await downloads.enqueue(
        title: 'No Key Game',
        url: server.originalFileUrl('game.zip'),
        kind: 'direct',
      );
      await waitForTerminalState(job);

      expect(job.state, 'done');
      expect(job.source, 'original');
      expect(await File(job.outPath!).readAsBytes(), payload);
      expect(server.requests.where((r) => r.path.startsWith('/v1/api/')), isEmpty);
    });

    test('unsupported hoster: original link used with no create call', () async {
      await Settings.instance.set('torbox_api_key', 'secret-key-123');
      final payload = utf8.encode('from-original-unsupported');
      server.originalFiles['sber-game.zip'] = payload;
      server.apiHandlers['webdl/hosters'] = (_) => const FakeJsonResponse(
        body: {
          'success': true,
          'error': null,
          'detail': 'ok',
          'data': [
            {
              'id': 74,
              'name': 'Google Drive',
              'status': true,
              'regex': r'^https?://drive\.google\.com/',
            },
          ],
        },
      );

      final downloads = Downloads(
        downloadsDir: tmp,
        torbox: TorBoxClient(baseUrl: server.apiBase),
      );
      final job = await downloads.enqueue(
        title: 'Unsupported Game',
        url: server.originalFileUrl('sber-game.zip'),
        kind: 'direct',
      );
      await waitForTerminalState(job);

      expect(job.state, 'done');
      expect(job.source, 'original');
      expect(await File(job.outPath!).readAsBytes(), payload);
      expect(server.requestsTo('/v1/api/webdl/hosters'), hasLength(1));
      expect(server.requestsTo('/v1/api/webdl/createwebdownload'), isEmpty);
    });

    test(
      'cache hit: downloads bytes from TorBox CDN with TorBox short_name and deletes entry afterwards',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        final originalBytes = utf8.encode('slow-original-bytes');
        final cdnBytes = utf8.encode('fast-torbox-cdn-bytes');
        server.originalFiles['raw-id'] = originalBytes;
        server.cdnFiles['torbox-real-game.zip'] = cdnBytes;

        server.apiHandlers['webdl/createwebdownload'] = (req) {
          expect(req.headers['authorization'], 'Bearer secret-key-123');
          final form = Uri.splitQueryString(req.body);
          expect(form['add_only_if_cached'], 'true');
          return const FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'Found cached web download. Using cached download.',
              'data': {'webdownload_id': 42, 'hash': 'deadbeef'},
            },
          );
        };
        server.apiHandlers['webdl/mylist'] = (req) {
          expect(req.queryParameters['id'], '42');
          expect(req.queryParameters['bypass_cache'], 'true');
          return const FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {
                'id': 42,
                'name': 'torbox-real-game.zip',
                'download_state': 'cached',
                'download_finished': true,
                'download_present': true,
                'progress': 1,
                'error': null,
                'files': [
                  {
                    'id': 7,
                    'name': 'torbox-real-game.zip/torbox-real-game.zip',
                    'short_name': 'torbox-real-game.zip',
                    'size': 21,
                  },
                ],
              },
            },
          );
        };
        server.apiHandlers['webdl/requestdl'] = (req) {
          expect(req.queryParameters['token'], 'secret-key-123');
          expect(req.queryParameters['web_id'], '42');
          expect(req.queryParameters['file_id'], '7');
          return FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'Web download requested successfully.',
              'data': server.cdnFileUrl('torbox-real-game.zip'),
            },
          );
        };

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
        );
        final job = await downloads.enqueue(
          title: 'Fast Game',
          url: server.originalFileUrl('raw-id'),
          kind: 'direct',
        );
        await waitForTerminalState(job);

        expect(job.state, 'done');
        expect(job.source, 'torbox');
        expect(job.fileName, 'torbox-real-game.zip');
        expect(job.outPath, p.join(tmp.path, 'torbox-real-game.zip'));
        expect(await File(job.outPath!).readAsBytes(), cdnBytes);

        // Original hoster was never hit; delete was sent to TorBox afterwards
        expect(server.requestsTo('/hoster/raw-id'), isEmpty);
        final deletes = server.requestsTo('/v1/api/webdl/controlwebdownload');
        expect(deletes, hasLength(1));
        final deleteBody = jsonDecode(deletes.single.body) as Map;
        expect(deleteBody['webdl_id'], 42);
        expect(deleteBody['operation'], 'delete');
      },
    );

    test('switched off: no TorBox traffic and original link is used', () async {
      await Settings.instance.set('torbox_api_key', 'secret-key-123');
      await Settings.instance.set('torbox_enabled', false);
      final payload = utf8.encode('from-original-disabled');
      server.originalFiles['disabled.zip'] = payload;

      final downloads = Downloads(
        downloadsDir: tmp,
        torbox: TorBoxClient(baseUrl: server.apiBase),
      );
      final job = await downloads.enqueue(
        title: 'Disabled Game',
        url: server.originalFileUrl('disabled.zip'),
        kind: 'direct',
      );
      await waitForTerminalState(job);

      expect(job.state, 'done');
      expect(job.source, 'original');
      expect(await File(job.outPath!).readAsBytes(), payload);
      expect(server.requests.where((r) => r.path.startsWith('/v1/api/')), isEmpty);
    });

    test(
      'not cached and other TorBox errors fall back to original link with fallbackReason',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        final payload = utf8.encode('original-fallback-bytes');
        server.originalFiles['uncached.zip'] = payload;
        server.originalFiles['server-err.zip'] = payload;

        // 1. DOWNLOAD_NOT_CACHED (HTTP 404)
        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              statusCode: 404,
              body: {
                'success': false,
                'error': 'DOWNLOAD_NOT_CACHED',
                'detail': 'Web download not found in cache.',
                'data': null,
              },
            );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
        );
        final job1 = await downloads.enqueue(
          title: 'Uncached Game',
          url: server.originalFileUrl('uncached.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(job1);

        expect(job1.state, 'done');
        expect(job1.source, 'original');
        expect(job1.fallbackReason, 'Web download not found in cache.');
        expect(await File(job1.outPath!).readAsBytes(), payload);

        // 2. HTTP 500 DOWNLOAD_SERVER_ERROR
        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              statusCode: 500,
              body: {
                'success': false,
                'error': 'DOWNLOAD_SERVER_ERROR',
                'detail': 'Google Drive folders are not supported.',
                'data': null,
              },
            );
        final job2 = await downloads.enqueue(
          title: 'Server Error Game',
          url: server.originalFileUrl('server-err.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(job2);

        expect(job2.state, 'done');
        expect(job2.source, 'original');
        expect(job2.fallbackReason, 'Google Drive folders are not supported.');
        expect(await File(job2.outPath!).readAsBytes(), payload);
      },
    );

    test(
      'status failure (error=null, finished&&!present) and multi-file items fall back to original link',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        final payload = utf8.encode('original-bytes');
        server.originalFiles['failed-status.zip'] = payload;
        server.originalFiles['folder-item.zip'] = payload;

        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {'webdownload_id': 99},
              },
            );

        // 1. Live-check failure shape: error is null, download_finished=true, download_present=false
        server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 99,
              'name': 'failed-status.zip',
              'download_state': 'failed (Processing)',
              'download_finished': true,
              'download_present': false,
              'progress': 1,
              'error': null,
              'files': <Object>[],
            },
          },
        );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
        );
        final job1 = await downloads.enqueue(
          title: 'Failed Status',
          url: server.originalFileUrl('failed-status.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(job1);

        expect(job1.state, 'done');
        expect(job1.source, 'original');
        expect(job1.fallbackReason, 'failed (Processing)');
        expect(await File(job1.outPath!).readAsBytes(), payload);

        // 2. Multi-file item (e.g. Yandex folder): falls back to original and deletes TorBox entry
        server.clearRequests();
        server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 99,
              'name': 'Folder Game',
              'download_state': 'cached',
              'download_finished': true,
              'download_present': true,
              'progress': 1,
              'error': null,
              'files': [
                {'id': 30, 'name': 'dir/a.apk', 'short_name': 'a.apk', 'size': 10},
                {'id': 0, 'name': 'dir/b.obb', 'short_name': 'b.obb', 'size': 20},
              ],
            },
          },
        );

        final job2 = await downloads.enqueue(
          title: 'Folder Item',
          url: server.originalFileUrl('folder-item.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(job2);

        expect(job2.state, 'done');
        expect(job2.source, 'original');
        expect(await File(job2.outPath!).readAsBytes(), payload);
        expect(server.requestsTo('/v1/api/webdl/controlwebdownload'), hasLength(1));
      },
    );

    test(
      'original link (not resolved direct link) is sent to TorBox createwebdownload',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        const originalGdriveShare =
            'https://drive.google.com/file/d/1AbCdEfGhIjKlMnOpQrStUvWxYz/view?usp=sharing';
        final cdnBytes = utf8.encode('gdrive-via-torbox');
        server.cdnFiles['gdrive-game.apk'] = cdnBytes;

        server.apiHandlers['webdl/hosters'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': [
              {
                'id': 74,
                'name': 'Google Drive',
                'status': true,
                'regex': r'^https?://(?:[^./]+\.)*drive\.google\.com(/|$)',
              },
            ],
          },
        );
        String? sentLink;
        server.apiHandlers['webdl/createwebdownload'] = (req) {
          final form = Uri.splitQueryString(req.body);
          sentLink = form['link'];
          return const FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {'webdownload_id': 77},
            },
          );
        };
        server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 77,
              'name': 'gdrive-game.apk',
              'download_state': 'cached',
              'download_finished': true,
              'download_present': true,
              'progress': 1,
              'files': [
                {
                  'id': 0,
                  'name': 'gdrive-game.apk/gdrive-game.apk',
                  'short_name': 'gdrive-game.apk',
                  'size': 17,
                },
              ],
            },
          },
        );
        server.apiHandlers['webdl/requestdl'] = (_) => FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': server.cdnFileUrl('gdrive-game.apk'),
          },
        );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
        );
        final job = await downloads.enqueue(
          title: 'GDrive Game',
          url: originalGdriveShare,
          kind: 'gdrive',
        );
        await waitForTerminalState(job);

        expect(job.state, 'done');
        expect(job.source, 'torbox');
        expect(sentLink, originalGdriveShare);
        expect(sentLink, isNot(contains('drive.usercontent.google.com')));
      },
    );

    test(
      'API key and TorBox download link never appear in log output or downloads.json',
      () async {
        const secretKey = 'tb-super-secret-api-key-9999';
        await Settings.instance.set('torbox_api_key', secretKey);
        final cdnBytes = utf8.encode('secret-cdn-payload');
        server.cdnFiles['secret-game.zip'] = cdnBytes;
        final cdnUrl = '${server.cdnFileUrl('secret-game.zip')}?token=$secretKey&sig=abcdef';

        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {'webdownload_id': 55},
              },
            );
        server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 55,
              'name': 'secret-game.zip',
              'download_state': 'cached',
              'download_finished': true,
              'download_present': true,
              'progress': 1,
              'files': [
                {
                  'id': 0,
                  'name': 'secret-game.zip/secret-game.zip',
                  'short_name': 'secret-game.zip',
                  'size': 18,
                },
              ],
            },
          },
        );
        server.apiHandlers['webdl/requestdl'] = (_) => FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': cdnUrl,
          },
        );

        final capturedLogs = <String>[];
        final prevDebugPrint = debugPrint;
        debugPrint = (String? message, {int? wrapWidth}) {
          if (message != null) capturedLogs.add(message);
        };
        try {
          final downloads = Downloads(
            downloadsDir: tmp,
            torbox: TorBoxClient(baseUrl: server.apiBase),
          );
          final job = await downloads.enqueue(
            title: 'Secret Game',
            url: server.originalFileUrl('secret-game.zip'),
            kind: 'direct',
          );
          await waitForTerminalState(job);
          expect(job.state, 'done');
          expect(job.source, 'torbox');
        } finally {
          debugPrint = prevDebugPrint;
        }

        final allLogs = capturedLogs.join('\n');
        expect(allLogs, isNot(contains(secretKey)));
        expect(allLogs, isNot(contains('/cdn/secret-game.zip')));
        expect(allLogs, isNot(contains('sig=abcdef')));

        final metaJson = await File(p.join(tmp.path, 'downloads.json')).readAsString();
        expect(metaJson, isNot(contains(secretKey)));
        expect(metaJson, isNot(contains('/cdn/')));
      },
    );

    test(
      'download and install chains into Installer when file came from TorBox',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        final cdnBytes = utf8.encode('fake-apk-bytes');
        server.cdnFiles['chained-game.apk'] = cdnBytes;

        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {'webdownload_id': 88},
              },
            );
        server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 88,
              'name': 'chained-game.apk',
              'download_state': 'cached',
              'download_finished': true,
              'download_present': true,
              'progress': 1,
              'files': [
                {
                  'id': 0,
                  'name': 'chained-game.apk/chained-game.apk',
                  'short_name': 'chained-game.apk',
                  'size': 14,
                },
              ],
            },
          },
        );
        server.apiHandlers['webdl/requestdl'] = (_) => FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': server.cdnFileUrl('chained-game.apk'),
          },
        );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
        );
        final job = await downloads.enqueue(
          title: 'Chained Game',
          url: server.originalFileUrl('chained-game.apk'),
          kind: 'direct',
          installAfter: InstallOptions(downloadOnly: true),
        );
        await waitForTerminalState(job);

        expect(job.state, 'done');
        expect(job.source, 'torbox');
        expect(job.chained, isNotNull);
        expect(job.chained!.sourcePath, job.outPath);
        expect(job.chained!.fromDownload, same(job));
        expect(job.chained!.displayName, 'Chained Game');

        // Clean up global installer queue
        Installer.instance.cancel(job.chained!);
        Installer.instance.jobs.remove(job.chained);
      },
    );
  });

  group('TorBox key problems and rate limits', () {
    test(
      'key rejected: shows one notice, subsequent downloads make no TorBox calls, changing key clears pause',
      () async {
        await Settings.instance.set('torbox_api_key', 'bad-key');
        final origBytes = utf8.encode('original-after-bad-key');
        final cdnBytes = utf8.encode('cdn-after-good-key');
        server.originalFiles['g1.zip'] = origBytes;
        server.originalFiles['g2.zip'] = origBytes;
        server.cdnFiles['g3.zip'] = cdnBytes;

        server.apiHandlers['webdl/createwebdownload'] = (req) {
          if (req.headers['authorization'] == 'Bearer bad-key') {
            return const FakeJsonResponse(
              statusCode: 401,
              body: {
                'success': false,
                'error': 'BAD_TOKEN',
                'detail': 'Invalid API token.',
                'data': null,
              },
            );
          }
          return const FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {'webdownload_id': 101},
            },
          );
        };
        server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 101,
              'name': 'g3.zip',
              'download_state': 'cached',
              'download_finished': true,
              'download_present': true,
              'progress': 1,
              'files': [
                {'id': 0, 'name': 'g3.zip/g3.zip', 'short_name': 'g3.zip', 'size': 18},
              ],
            },
          },
        );
        server.apiHandlers['webdl/requestdl'] = (_) => FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': server.cdnFileUrl('g3.zip'),
          },
        );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
        );

        // First download triggers BAD_TOKEN and sets the single notice
        final j1 = await downloads.enqueue(
          title: 'Game 1',
          url: server.originalFileUrl('g1.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(j1);
        expect(j1.state, 'done');
        expect(j1.source, 'original');
        expect(downloads.torboxKeyNotice, 'Invalid API token.');

        // Second download makes NO TorBox calls at all
        server.clearRequests();
        final j2 = await downloads.enqueue(
          title: 'Game 2',
          url: server.originalFileUrl('g2.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(j2);
        expect(j2.state, 'done');
        expect(j2.source, 'original');
        expect(server.requests.where((r) => r.path.startsWith('/v1/api/')), isEmpty);

        // Changing the key clears the pause and notice, and TorBox works again
        await Settings.instance.set('torbox_api_key', 'good-key');
        expect(downloads.torboxKeyNotice, isNull);

        final j3 = await downloads.enqueue(
          title: 'Game 3',
          url: server.originalFileUrl('g3.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(j3);
        expect(j3.state, 'done');
        expect(j3.source, 'torbox');
        expect(await File(j3.outPath!).readAsBytes(), cdnBytes);
      },
    );

    test(
      'rate limited: pauses quietly during cooldown and resumes after injectable clock passes it',
      () async {
        await Settings.instance.set('torbox_api_key', 'rate-key');
        var now = DateTime.utc(2026, 11, 28, 12, 0, 0);
        final origBytes = utf8.encode('original-during-cooldown');
        final cdnBytes = utf8.encode('cdn-after-cooldown');
        server.originalFiles['r1.zip'] = origBytes;
        server.originalFiles['r2.zip'] = origBytes;
        server.cdnFiles['r3.zip'] = cdnBytes;

        var rateLimited = true;
        server.apiHandlers['webdl/createwebdownload'] = (_) {
          if (rateLimited) {
            return const FakeJsonResponse(
              statusCode: 429,
              body: {
                'success': false,
                'error': 'RATE_LIMIT_EXCEEDED',
                'detail': '60 per 1 hour',
                'data': null,
              },
            );
          }
          return const FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {'webdownload_id': 202},
            },
          );
        };
        server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 202,
              'name': 'r3.zip',
              'download_state': 'cached',
              'download_finished': true,
              'download_present': true,
              'progress': 1,
              'files': [
                {'id': 0, 'name': 'r3.zip/r3.zip', 'short_name': 'r3.zip', 'size': 18},
              ],
            },
          },
        );
        server.apiHandlers['webdl/requestdl'] = (_) => FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': server.cdnFileUrl('r3.zip'),
          },
        );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase, clock: () => now),
          clock: () => now,
        );

        // 1. Hit rate limit -> falls back quietly (no key notice)
        final j1 = await downloads.enqueue(
          title: 'Rate 1',
          url: server.originalFileUrl('r1.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(j1);
        expect(j1.state, 'done');
        expect(j1.source, 'original');
        expect(downloads.torboxKeyNotice, isNull);

        // 2. 10 minutes later (still within default 15-min cooldown): NO TorBox calls
        now = now.add(const Duration(minutes: 10));
        rateLimited = false;
        server.clearRequests();
        final j2 = await downloads.enqueue(
          title: 'Rate 2',
          url: server.originalFileUrl('r2.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(j2);
        expect(j2.state, 'done');
        expect(j2.source, 'original');
        expect(server.requests.where((r) => r.path.startsWith('/v1/api/')), isEmpty);

        // 3. 6 more minutes later (16 min total > 15 min): TorBox is used again
        now = now.add(const Duration(minutes: 6));
        final j3 = await downloads.enqueue(
          title: 'Rate 3',
          url: server.originalFileUrl('r3.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(j3);
        expect(j3.state, 'done');
        expect(j3.source, 'torbox');
        expect(await File(j3.outPath!).readAsBytes(), cdnBytes);
      },
    );

    test(
      'TorBoxClient.checkKey reports valid account with plan name or invalid key',
      () async {
        final client = TorBoxClient(baseUrl: server.apiBase);

        // Default fake user/me returns plan 1 (Essential)
        final okRes = await client.checkKey(apiKey: 'valid-key');
        expect(okRes.isOk, isTrue);
        expect(okRes.data?.plan, 1);
        expect(okRes.data?.planName, 'Essential');

        // Invalid key
        server.apiHandlers['user/me'] = (_) => const FakeJsonResponse(
          statusCode: 401,
          body: {
            'success': false,
            'error': 'BAD_TOKEN',
            'detail': 'Invalid token',
            'data': null,
          },
        );
        final badRes = await client.checkKey(apiKey: 'bad-key');
        expect(badRes.isOk, isFalse);
        expect(badRes.outcome, TorBoxOutcome.keyUnusable);
      },
    );
  });
}
