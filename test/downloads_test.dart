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

Future<void> waitForState(
  DownloadJob job,
  DownloadState targetState, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  if (job.state == targetState) return;
  final completer = Completer<void>();
  void listener() {
    if (job.state == targetState) {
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

Future<void> waitForTerminalState(
  DownloadJob job, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  if (job.state == DownloadState.done || job.state == DownloadState.failed) {
    return;
  }
  final completer = Completer<void>();
  void listener() {
    if (job.state == DownloadState.done || job.state == DownloadState.failed) {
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
    await Settings.instance.set('torbox_on_miss', 'fetch');
    await Settings.instance.set('max_concurrent_downloads', 3);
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

      expect(job.state, DownloadState.done);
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

  test('a failed download survives a restart and Retry resumes it', () async {
    final payload = List<int>.generate(64, (i) => i);
    server.originalFiles['failed-game.zip'] = payload;
    await File(
      p.join(tmp.path, 'failed-game.zip.part'),
    ).writeAsBytes(payload.sublist(0, 24));
    await File(p.join(tmp.path, 'downloads.json')).writeAsString(
      jsonEncode([
        {
          'id': '1',
          'title': 'Failed Game',
          'url': server.originalFileUrl('failed-game.zip'),
          'kind': 'direct',
          'fileName': 'failed-game.zip',
          'source': 'original',
          'state': 'failed',
          'error': 'HttpException: Connection closed',
        },
      ]),
    );

    final downloads = Downloads(downloadsDir: tmp);
    await downloads.init();
    final job = downloads.jobs.single;
    // restored as failed, not restarted on its own
    expect(job.state, DownloadState.failed);
    expect(job.error, 'HttpException: Connection closed');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.requestsTo('/hoster/failed-game.zip'), isEmpty);

    downloads.retry(job);
    await waitForTerminalState(job);
    expect(job.state, DownloadState.done);
    expect(await File(job.outPath!).readAsBytes(), payload);
    expect(
      server.requestsTo('/hoster/failed-game.zip').single.headers['range'],
      'bytes=24-',
    );
  });

  test('a failed download is saved to downloads.json', () async {
    final downloads = Downloads(downloadsDir: tmp);
    final job = await downloads.enqueue(
      title: 'Missing Game',
      url: server.originalFileUrl('missing-game.zip'),
      kind: 'direct',
    );
    await waitForTerminalState(job);
    expect(job.state, DownloadState.failed);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final saved =
        jsonDecode(
              await File(p.join(tmp.path, 'downloads.json')).readAsString(),
            )
            as List;
    expect(saved.single['state'], 'failed');
    expect(saved.single['error'], isNotNull);
  });

  test('restored download keeps why it left TorBox', () async {
    server.originalFiles['fell-back.zip'] = utf8.encode('fell-back');
    final downloads = Downloads(downloadsDir: tmp);
    await File(p.join(tmp.path, 'downloads.json')).writeAsString(
      jsonEncode([
        {
          'id': '1',
          'title': 'Fell Back',
          'url': server.originalFileUrl('fell-back.zip'),
          'kind': 'direct',
          'fileName': 'fell-back.zip',
          'source': 'original',
          'fallbackReason': 'failed (Processing)',
        },
      ]),
    );

    await downloads.init();
    final job = downloads.jobs.single;
    expect(job.fallbackReason, 'failed (Processing)');
    await waitForTerminalState(job);
    expect(job.state, DownloadState.done);
    expect(job.fallbackReason, 'failed (Processing)');
  });

  test(
    'remove deletes the partial .part file but keeps finished downloads',
    () async {
      final downloads = Downloads(
        downloadsDir: tmp,
        dio: Dio(BaseOptions(connectTimeout: const Duration(seconds: 5))),
      );

      // A failed download with partial bytes on disk (as cancel leaves it).
      final failed = await downloads.enqueue(
        title: 'Gone Game',
        url: server.originalFileUrl('gone-game.zip'),
        kind: 'direct',
      );
      await waitForTerminalState(failed);
      expect(failed.state, DownloadState.failed);
      expect(failed.fileName, isNotNull);
      final part = File(p.join(tmp.path, '${failed.fileName}.part'));
      await part.writeAsBytes([1, 2, 3]);

      // A finished download next to it.
      server.originalFiles['kept-game.zip'] = utf8.encode('kept');
      final done = await downloads.enqueue(
        title: 'Kept Game',
        url: server.originalFileUrl('kept-game.zip'),
        kind: 'direct',
      );
      await waitForTerminalState(done);
      expect(done.state, DownloadState.done);

      await downloads.remove(failed);
      expect(await part.exists(), isFalse);
      expect(downloads.jobs, isNot(contains(failed)));

      await downloads.remove(done);
      expect(await File(done.outPath!).exists(), isTrue);
      expect(downloads.jobs, isNot(contains(done)));
    },
  );

  test(
    'TorBox CDN transfer failing partway deletes its partial before falling back',
    () async {
      await Settings.instance.set('torbox_api_key', 'secret-key-123');
      await Settings.instance.set('torbox_on_miss', 'original');
      final origBytes = utf8.encode('original-bytes-after-cdn-drop');
      server.originalFiles['drop-game.zip'] = origBytes;
      server.cdnFiles['torbox-drop.zip'] = List<int>.generate(
        4096,
        (i) => i % 256,
      );
      server.cdnTruncated.add('torbox-drop.zip');

      server.apiHandlers['webdl/createwebdownload'] = (_) =>
          const FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {'webdownload_id': 77},
            },
          );
      server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
        body: {
          'success': true,
          'error': null,
          'detail': 'ok',
          'data': {
            'id': 77,
            'name': 'torbox-drop.zip',
            'download_state': 'cached',
            'download_finished': true,
            'download_present': true,
            'progress': 1,
            'error': null,
            'files': [
              {
                'id': 1,
                'name': 'torbox-drop.zip',
                'short_name': 'torbox-drop.zip',
                'size': 4096,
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
          'data': server.cdnFileUrl('torbox-drop.zip'),
        },
      );

      final downloads = Downloads(
        downloadsDir: tmp,
        torbox: TorBoxClient(baseUrl: server.apiBase),
      );
      final job = await downloads.enqueue(
        title: 'Drop Game',
        url: server.originalFileUrl('drop-game.zip'),
        kind: 'direct',
      );
      await waitForTerminalState(job);

      expect(job.state, DownloadState.done);
      expect(job.source, 'original');
      expect(job.fallbackReason, isNotNull);
      expect(await File(job.outPath!).readAsBytes(), origBytes);
      expect(server.requestsTo('/cdn/torbox-drop.zip'), isNotEmpty);
      // No TorBox partial left behind.
      final leftovers = tmp
          .listSync()
          .where((e) => e.path.endsWith('.part'))
          .toList();
      expect(leftovers, isEmpty);
    },
  );

  test('dropped original download reconnects and resumes', () async {
    final payload = List<int>.generate(64 * 1024, (i) => i % 251);
    server.originalFiles['flaky-game.zip'] = payload;
    server.originalDrops['flaky-game.zip'] = 3;

    final downloads = Downloads(
      downloadsDir: tmp,
      retryDelay: const Duration(milliseconds: 10),
    );
    final job = await downloads.enqueue(
      title: 'Flaky Game',
      url: server.originalFileUrl('flaky-game.zip'),
      kind: 'direct',
    );
    await waitForTerminalState(job);

    expect(job.state, DownloadState.done);
    expect(job.reconnecting, isFalse);
    expect(await File(job.outPath!).readAsBytes(), payload);
    final reqs = server.requestsTo('/hoster/flaky-game.zip');
    expect(reqs, hasLength(4));
    expect(reqs.first.headers['range'], isNull);
    // every reconnect resumes where the last one stopped
    for (final r in reqs.skip(1)) {
      expect(r.headers['range'], matches(RegExp(r'^bytes=[1-9]\d*-$')));
    }
  });

  test('a download that keeps dropping without progress gives up', () async {
    server.originalFiles['dead-game.zip'] = [1];
    // a 1-byte file dropped halfway sends 0 bytes: no progress, ever
    server.originalDrops['dead-game.zip'] = 100;

    final downloads = Downloads(
      downloadsDir: tmp,
      retryDelay: const Duration(milliseconds: 1),
    );
    final job = await downloads.enqueue(
      title: 'Dead Game',
      url: server.originalFileUrl('dead-game.zip'),
      kind: 'direct',
    );
    await waitForTerminalState(job);

    expect(job.state, DownloadState.failed);
    expect(job.reconnecting, isFalse);
    // first try plus 4 reconnects without progress
    expect(server.requestsTo('/hoster/dead-game.zip'), hasLength(5));
  });

  test('restart drops a hung connection and resumes from the .part', () async {
    final payload = List<int>.generate(64 * 1024, (i) => i % 251);
    server.originalFiles['hung-game.zip'] = payload;
    final hang = Completer<void>();
    server.originalStalls['hung-game.zip'] = hang;

    final downloads = Downloads(downloadsDir: tmp);
    final job = await downloads.enqueue(
      title: 'Hung Game',
      url: server.originalFileUrl('hung-game.zip'),
      kind: 'direct',
    );
    while (job.received == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(job.state, DownloadState.downloading);

    // the network comes back; the next request is served normally
    server.originalStalls.remove('hung-game.zip');
    await downloads.restart(job);
    await waitForTerminalState(job);
    hang.complete();

    expect(job.state, DownloadState.done);
    expect(await File(job.outPath!).readAsBytes(), payload);
    final reqs = server.requestsTo('/hoster/hung-game.zip');
    expect(reqs, hasLength(2));
    expect(reqs.last.headers['range'], 'bytes=${payload.length ~/ 2}-');
  });

  test('pause keeps the .part and resume continues from it', () async {
    final payload = List<int>.generate(64 * 1024, (i) => i % 251);
    server.originalFiles['paused-game.zip'] = payload;
    final hang = Completer<void>();
    server.originalStalls['paused-game.zip'] = hang;

    final downloads = Downloads(downloadsDir: tmp);
    final job = await downloads.enqueue(
      title: 'Paused Game',
      url: server.originalFileUrl('paused-game.zip'),
      kind: 'direct',
    );
    while (job.received == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    await downloads.pause(job);
    expect(job.state, DownloadState.paused);
    expect(job.error, isNull);
    final part = File(p.join(tmp.path, 'paused-game.zip.part'));
    expect(await part.length(), payload.length ~/ 2);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final saved =
        jsonDecode(
              await File(p.join(tmp.path, 'downloads.json')).readAsString(),
            )
            as List;
    expect(saved.single['state'], 'paused');

    server.originalStalls.remove('paused-game.zip');
    downloads.resume(job);
    await waitForTerminalState(job);
    hang.complete();

    expect(job.state, DownloadState.done);
    expect(await File(job.outPath!).readAsBytes(), payload);
    final reqs = server.requestsTo('/hoster/paused-game.zip');
    expect(reqs, hasLength(2));
    expect(reqs.last.headers['range'], 'bytes=${payload.length ~/ 2}-');
  });

  test('a paused download stays paused after a restart', () async {
    final payload = List<int>.generate(64, (i) => i);
    server.originalFiles['still-paused.zip'] = payload;
    await File(
      p.join(tmp.path, 'still-paused.zip.part'),
    ).writeAsBytes(payload.sublist(0, 20));
    await File(p.join(tmp.path, 'downloads.json')).writeAsString(
      jsonEncode([
        {
          'id': '1',
          'title': 'Still Paused',
          'url': server.originalFileUrl('still-paused.zip'),
          'kind': 'direct',
          'fileName': 'still-paused.zip',
          'source': 'original',
          'state': 'paused',
        },
      ]),
    );

    final downloads = Downloads(downloadsDir: tmp);
    await downloads.init();
    final job = downloads.jobs.single;
    expect(job.state, DownloadState.paused);
    expect(job.received, 20);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(server.requestsTo('/hoster/still-paused.zip'), isEmpty);

    downloads.resume(job);
    await waitForTerminalState(job);
    expect(job.state, DownloadState.done);
    expect(await File(job.outPath!).readAsBytes(), payload);
    expect(
      server.requestsTo('/hoster/still-paused.zip').single.headers['range'],
      'bytes=20-',
    );
  });

  test('a transfer that receives nothing for a while reconnects', () async {
    final payload = List<int>.generate(64 * 1024, (i) => i % 251);
    server.originalFiles['silent-game.zip'] = payload;
    final hang = Completer<void>();
    server.originalStalls['silent-game.zip'] = hang;

    final downloads = Downloads(
      downloadsDir: tmp,
      retryDelay: const Duration(milliseconds: 10),
      stallTimeout: const Duration(milliseconds: 300),
    );
    final job = await downloads.enqueue(
      title: 'Silent Game',
      url: server.originalFileUrl('silent-game.zip'),
      kind: 'direct',
    );
    while (job.received == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    server.originalStalls.remove('silent-game.zip');
    await waitForTerminalState(job);
    hang.complete();

    expect(job.state, DownloadState.done);
    expect(await File(job.outPath!).readAsBytes(), payload);
    expect(server.requestsTo('/hoster/silent-game.zip'), hasLength(2));
  });

  test('a 404 from the original link fails without reconnecting', () async {
    final downloads = Downloads(
      downloadsDir: tmp,
      retryDelay: const Duration(milliseconds: 1),
    );
    final job = await downloads.enqueue(
      title: 'Missing Game',
      url: server.originalFileUrl('missing-game.zip'),
      kind: 'direct',
    );
    await waitForTerminalState(job);
    expect(job.state, DownloadState.failed);
    expect(server.requestsTo('/hoster/missing-game.zip'), hasLength(1));
  });

  test(
    'speed drops to 0 while a connection stalls, without waiting for bytes',
    () async {
      final payload = List<int>.generate(256 * 1024, (i) => i % 256);
      server.originalFiles['stall-game.zip'] = payload;
      final resume = Completer<void>();
      server.originalStalls['stall-game.zip'] = resume;

      final downloads = Downloads(
        downloadsDir: tmp,
        speedSampleInterval: const Duration(milliseconds: 50),
      );
      final job = await downloads.enqueue(
        title: 'Stall Game',
        url: server.originalFileUrl('stall-game.zip'),
        kind: 'direct',
      );

      Future<void> waitFor(bool Function() cond) async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (!cond()) {
          if (DateTime.now().isAfter(deadline)) {
            fail('timed out: state=${job.state} speed=${job.speed}');
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }

      // first half arrives: a speed shows up
      await waitFor(() => job.speed > 0);
      expect(job.state, DownloadState.downloading);
      // then the connection goes quiet: speed falls to 0 with no new chunks
      await waitFor(() => job.speed == 0);
      expect(job.state, DownloadState.downloading);
      expect(job.received, lessThan(payload.length));

      resume.complete();
      await waitForTerminalState(job);
      expect(job.state, DownloadState.done);
      expect(job.speed, 0);
      expect(await File(job.outPath!).readAsBytes(), payload);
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

      expect(downloads.jobs.first.state, DownloadState.done);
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

      expect(downloads2.jobs.first.state, DownloadState.done);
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

      expect(job.state, DownloadState.done);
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

      expect(job.state, DownloadState.done);
      expect(job.source, 'original');
      expect(await File(job.outPath!).readAsBytes(), payload);
      expect(server.requestsTo('/v1/api/webdl/hosters'), hasLength(1));
      expect(server.requestsTo('/v1/api/webdl/createwebdownload'), isEmpty);
    });

    test(
      'cache hit: downloads bytes from TorBox CDN with TorBox short_name and deletes entry afterwards',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        await Settings.instance.set('torbox_on_miss', 'original');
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

        expect(job.state, DownloadState.done);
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

      expect(job.state, DownloadState.done);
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

        expect(job1.state, DownloadState.done);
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

        expect(job2.state, DownloadState.done);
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

        expect(job1.state, DownloadState.done);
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

        expect(job2.state, DownloadState.done);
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

        expect(job.state, DownloadState.done);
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
          expect(job.state, DownloadState.done);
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

        expect(job.state, DownloadState.done);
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
        expect(j1.state, DownloadState.done);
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
        expect(j2.state, DownloadState.done);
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
        expect(j3.state, DownloadState.done);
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
        expect(j1.state, DownloadState.done);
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
        expect(j2.state, DownloadState.done);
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
        expect(j3.state, DownloadState.done);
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

    test(
      'dismissing key notice keeps TorBox unusable and checkTorBoxCacheFor paused until key changes',
      () async {
        await Settings.instance.set('torbox_api_key', 'bad-dismiss-key');
        server.originalFiles['d1.zip'] = utf8.encode('orig-d1');

        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              statusCode: 401,
              body: {
                'success': false,
                'error': 'BAD_TOKEN',
                'detail': 'Invalid API token.',
                'data': null,
              },
            );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
        );

        final j1 = await downloads.enqueue(
          title: 'Dismiss Test',
          url: server.originalFileUrl('d1.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(j1);
        expect(downloads.torboxKeyNotice, 'Invalid API token.');
        expect(downloads.isTorBoxUsable, isFalse);

        // Dismissing the banner clears the notice, NOT the session pause.
        downloads.dismissTorBoxKeyNotice();
        expect(downloads.torboxKeyNotice, isNull);
        expect(downloads.isTorBoxUsable, isFalse);

        server.clearRequests();
        final cached = await downloads.checkTorBoxCacheFor([
          server.originalFileUrl('d2.zip'),
        ]);
        expect(cached, isEmpty);
        expect(server.requests.where((r) => r.path.startsWith('/v1/api/')), isEmpty);
      },
    );

    test(
      'unified session pause: checkTorBoxCacheFor key rejection and rate limit pause downloads and vice versa',
      () async {
        var now = DateTime.utc(2026, 11, 28, 12, 0, 0);
        await Settings.instance.set('torbox_api_key', 'bad-cache-key');
        final origBytes = utf8.encode('orig-bytes');
        server.originalFiles['u1.zip'] = origBytes;
        server.originalFiles['u2.zip'] = origBytes;
        server.originalFiles['u3.zip'] = origBytes;

        // 1. Key rejection from checkTorBoxCacheFor sets notice and pauses downloads.
        server.apiHandlers['webdl/checkcached'] = (_) => const FakeJsonResponse(
          statusCode: 401,
          body: {
            'success': false,
            'error': 'BAD_TOKEN',
            'detail': 'Rejected during cache check',
            'data': null,
          },
        );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase, clock: () => now),
          clock: () => now,
        );

        final cached1 = await downloads.checkTorBoxCacheFor([
          server.originalFileUrl('u1.zip'),
        ]);
        expect(cached1, isEmpty);
        expect(downloads.torboxKeyNotice, 'Rejected during cache check');
        expect(downloads.isTorBoxUsable, isFalse);

        server.clearRequests();
        final j1 = await downloads.enqueue(
          title: 'Paused By Cache Reject',
          url: server.originalFileUrl('u1.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(j1);
        expect(j1.state, DownloadState.done);
        expect(j1.source, 'original');
        expect(server.requests.where((r) => r.path.startsWith('/v1/api/')), isEmpty);

        // 2. Switching to a new key clears rejection; rate limit from checkTorBoxCacheFor pauses downloads.
        await Settings.instance.set('torbox_api_key', 'rate-limited-key');
        expect(downloads.isTorBoxUsable, isTrue);
        expect(downloads.torboxKeyNotice, isNull);

        server.apiHandlers['webdl/checkcached'] = (_) => const FakeJsonResponse(
          statusCode: 429,
          body: {
            'success': false,
            'error': 'RATE_LIMIT_EXCEEDED',
            'detail': 'Too many requests',
            'data': null,
          },
        );

        final cached2 = await downloads.checkTorBoxCacheFor([
          server.originalFileUrl('u2.zip'),
        ]);
        expect(cached2, isEmpty);
        expect(downloads.torboxKeyNotice, isNull);
        expect(downloads.isTorBoxUsable, isFalse);

        server.clearRequests();
        final j2 = await downloads.enqueue(
          title: 'Paused By Cache Rate Limit',
          url: server.originalFileUrl('u2.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(j2);
        expect(j2.state, DownloadState.done);
        expect(j2.source, 'original');
        expect(server.requests.where((r) => r.path.startsWith('/v1/api/')), isEmpty);

        // 3. Advance past cooldown -> rate limit from download pauses checkTorBoxCacheFor.
        now = now.add(const Duration(minutes: 16));
        expect(downloads.isTorBoxUsable, isTrue);

        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              statusCode: 429,
              body: {
                'success': false,
                'error': 'RATE_LIMIT_EXCEEDED',
                'detail': '60 per 1 hour',
                'data': null,
              },
            );
        server.apiHandlers['webdl/checkcached'] = (_) => const FakeJsonResponse(
          body: {'success': true, 'error': null, 'detail': 'ok', 'data': <Object>[]},
        );

        final j3 = await downloads.enqueue(
          title: 'Triggers Download Rate Limit',
          url: server.originalFileUrl('u3.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(j3);
        expect(j3.state, DownloadState.done);
        expect(j3.source, 'original');
        expect(downloads.isTorBoxUsable, isFalse);

        server.clearRequests();
        final cached3 = await downloads.checkTorBoxCacheFor([
          server.originalFileUrl('u3.zip'),
        ]);
        expect(cached3, isEmpty);
        expect(server.requests.where((r) => r.path.startsWith('/v1/api/')), isEmpty);
      },
    );
  });

  group('TorBox fetch (cache miss)', () {
    test(
      'miss with "fetch": stage sequence goes torbox_fetching with progress/speed/eta, then downloading from TorBox, then done',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        // Default torbox_on_miss is 'fetch'
        final cdnBytes = utf8.encode('fetched-via-torbox-cdn-bytes');
        server.cdnFiles['fetched-game.zip'] = cdnBytes;

        server.apiHandlers['webdl/createwebdownload'] = (req) {
          final form = Uri.splitQueryString(req.body);
          expect(form.containsKey('add_only_if_cached'), isFalse);
          return const FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'Web download started.',
              'data': {'webdownload_id': 301},
            },
          );
        };

        var pollCount = 0;
        server.apiHandlers['webdl/mylist'] = (req) {
          pollCount++;
          if (pollCount == 1) {
            return const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {
                  'id': 301,
                  'name': 'fetched-game.zip',
                  'download_state': 'downloading',
                  'download_finished': false,
                  'download_present': false,
                  'progress': 0.25,
                  'download_speed': 1024000,
                  'eta': 45,
                  'error': null,
                  'files': <Object>[],
                },
              },
            );
          }
          if (pollCount == 2) {
            return const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {
                  'id': 301,
                  'name': 'fetched-game.zip',
                  'download_state': 'downloading',
                  'download_finished': false,
                  'download_present': false,
                  'progress': 0.75,
                  'download_speed': 2048000,
                  'eta': 12,
                  'error': null,
                  'files': <Object>[],
                },
              },
            );
          }
          return const FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {
                'id': 301,
                'name': 'fetched-game.zip',
                'download_state': 'completed',
                'download_finished': true,
                'download_present': true,
                'progress': 1.0,
                'download_speed': 0,
                'eta': 0,
                'error': null,
                'files': [
                  {
                    'id': 5,
                    'name': 'fetched-game.zip/fetched-game.zip',
                    'short_name': 'fetched-game.zip',
                    'size': 28,
                  },
                ],
              },
            },
          );
        };

        server.apiHandlers['webdl/requestdl'] = (req) {
          expect(req.queryParameters['web_id'], '301');
          expect(req.queryParameters['file_id'], '5');
          return FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': server.cdnFileUrl('fetched-game.zip'),
            },
          );
        };

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );

        final states = <DownloadState>[];
        final fetchSnapshots = <({double progress, int speed, int eta, String? stage})>[];

        final job = await downloads.enqueue(
          title: 'Fetched Game',
          url: server.originalFileUrl('fetched-game.zip'),
          kind: 'direct',
        );
        void observer() {
          if (states.isEmpty || states.last != job.state) {
            states.add(job.state);
          }
          if (job.state == DownloadState.torboxFetching) {
            final snap = (
              progress: job.torboxProgress,
              speed: job.torboxSpeed,
              eta: job.torboxEta,
              stage: job.torboxStage,
            );
            if (fetchSnapshots.isEmpty || fetchSnapshots.last != snap) {
              fetchSnapshots.add(snap);
            }
          }
        }

        job.addListener(observer);
        try {
          await waitForTerminalState(job);
        } finally {
          job.removeListener(observer);
        }

        expect(job.state, DownloadState.done);
        expect(job.source, 'torbox');
        expect(job.fileName, 'fetched-game.zip');
        expect(await File(job.outPath!).readAsBytes(), cdnBytes);

        expect(
          states,
          containsAllInOrder([
            DownloadState.torboxFetching,
            DownloadState.downloading,
            DownloadState.done,
          ]),
        );
        expect(
          fetchSnapshots,
          containsAllInOrder([
            (progress: 0.25, speed: 1024000, eta: 45, stage: 'fetching'),
            (progress: 0.75, speed: 2048000, eta: 12, stage: 'fetching'),
          ]),
        );

        // Create called once, delete called once after completion
        expect(server.requestsTo('/v1/api/webdl/createwebdownload'), hasLength(1));
        expect(server.requestsTo('/v1/api/webdl/controlwebdownload'), hasLength(1));
      },
    );

    test(
      'miss with "original": original link used and create was sent with add_only_if_cached',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        await Settings.instance.set('torbox_on_miss', 'original');
        final origBytes = utf8.encode('original-on-miss-bytes');
        server.originalFiles['miss-orig.zip'] = origBytes;

        String? addOnlyIfCached;
        server.apiHandlers['webdl/createwebdownload'] = (req) {
          final form = Uri.splitQueryString(req.body);
          addOnlyIfCached = form['add_only_if_cached'];
          return const FakeJsonResponse(
            statusCode: 404,
            body: {
              'success': false,
              'error': 'DOWNLOAD_NOT_CACHED',
              'detail': 'Web download not found in cache.',
              'data': null,
            },
          );
        };

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );
        final job = await downloads.enqueue(
          title: 'Miss Original',
          url: server.originalFileUrl('miss-orig.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(job);

        expect(addOnlyIfCached, 'true');
        expect(job.state, DownloadState.done);
        expect(job.source, 'original');
        expect(await File(job.outPath!).readAsBytes(), origBytes);
      },
    );

    test(
      'a TorBox-fetch job does not take up a slot: with max concurrent 1, another queued download runs meanwhile',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        await Settings.instance.set('max_concurrent_downloads', 1);
        final secondBytes = utf8.encode('second-game-runs-while-first-fetches');
        final firstCdnBytes = utf8.encode('first-game-after-fetch');
        server.originalFiles['second.zip'] = secondBytes;
        server.cdnFiles['first.zip'] = firstCdnBytes;

        // Only first.zip is supported by TorBox; second.zip goes straight to original
        server.apiHandlers['webdl/hosters'] = (_) => FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': [
              {
                'id': 1,
                'name': 'Fake First Only',
                'status': true,
                'regex': '^https?://127\\.0\\.0\\.1:${server.port}/hoster/first\\.zip\$',
              },
            ],
          },
        );
        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {'webdownload_id': 302},
              },
            );

        var firstReady = false;
        server.apiHandlers['webdl/mylist'] = (_) => FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 302,
              'name': 'first.zip',
              'download_state': firstReady ? 'completed' : 'downloading',
              'download_finished': firstReady,
              'download_present': firstReady,
              'progress': firstReady ? 1.0 : 0.3,
              'download_speed': firstReady ? 0 : 500000,
              'eta': firstReady ? 0 : 60,
              'error': null,
              'files': firstReady
                  ? [
                      {
                        'id': 0,
                        'name': 'first.zip/first.zip',
                        'short_name': 'first.zip',
                        'size': firstCdnBytes.length,
                      },
                    ]
                  : <Object>[],
            },
          },
        );
        server.apiHandlers['webdl/requestdl'] = (_) => FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': server.cdnFileUrl('first.zip'),
          },
        );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );

        final job1 = await downloads.enqueue(
          title: 'First Fetching',
          url: server.originalFileUrl('first.zip'),
          kind: 'direct',
        );
        await waitForState(job1, DownloadState.torboxFetching);

        // While job1 is still fetching on TorBox, enqueue job2 with max_concurrent_downloads = 1
        final job2 = await downloads.enqueue(
          title: 'Second Running',
          url: server.originalFileUrl('second.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(job2);

        expect(job2.state, DownloadState.done);
        expect(job2.source, 'original');
        expect(await File(job2.outPath!).readAsBytes(), secondBytes);
        // job1 is still in torbox_fetching the whole time
        expect(job1.state, DownloadState.torboxFetching);

        // Now let job1 finish
        firstReady = true;
        await waitForTerminalState(job1);
        expect(job1.state, DownloadState.done);
        expect(job1.source, 'torbox');
        expect(await File(job1.outPath!).readAsBytes(), firstCdnBytes);
      },
    );

    test(
      'switching to the original link during a fetch deletes the TorBox entry and completes from the original link',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        final origBytes = utf8.encode('switched-to-original-bytes');
        server.originalFiles['switch-me.zip'] = origBytes;

        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {'webdownload_id': 303},
              },
            );
        server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 303,
              'name': 'switch-me.zip',
              'download_state': 'downloading',
              'download_finished': false,
              'download_present': false,
              'progress': 0.1,
              'download_speed': 100,
              'eta': 9999,
              'error': null,
              'files': <Object>[],
            },
          },
        );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );

        final job = await downloads.enqueue(
          title: 'Switch Me',
          url: server.originalFileUrl('switch-me.zip'),
          kind: 'direct',
        );
        await waitForState(job, DownloadState.torboxFetching);

        await downloads.switchToOriginal(job);
        await waitForTerminalState(job);

        expect(job.state, DownloadState.done);
        expect(job.source, 'original');
        expect(await File(job.outPath!).readAsBytes(), origBytes);

        final deletes = server.requestsTo('/v1/api/webdl/controlwebdownload');
        expect(deletes, hasLength(1));
        final deleteBody = jsonDecode(deletes.single.body) as Map;
        expect(deleteBody['webdl_id'], 303);
        expect(deleteBody['operation'], 'delete');
      },
    );

    test(
      'cancelling during a fetch deletes the TorBox entry',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');

        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {'webdownload_id': 304},
              },
            );
        server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 304,
              'name': 'cancel-me.zip',
              'download_state': 'downloading',
              'download_finished': false,
              'download_present': false,
              'progress': 0.2,
              'download_speed': 500,
              'eta': 120,
              'error': null,
              'files': <Object>[],
            },
          },
        );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );

        final job = await downloads.enqueue(
          title: 'Cancel Me',
          url: server.originalFileUrl('cancel-me.zip'),
          kind: 'direct',
        );
        await waitForState(job, DownloadState.torboxFetching);

        await downloads.cancel(job);

        expect(job.state, DownloadState.failed);
        expect(job.error, 'cancelled');
        final deletes = server.requestsTo('/v1/api/webdl/controlwebdownload');
        expect(deletes, hasLength(1));
        final deleteBody = jsonDecode(deletes.single.body) as Map;
        expect(deleteBody['webdl_id'], 304);
        expect(deleteBody['operation'], 'delete');
      },
    );

    test(
      'error reported during fetch falls back automatically, and stalled does not',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        final origBytes = utf8.encode('fallback-after-stall-and-error');
        server.originalFiles['stall-then-fail.zip'] = origBytes;

        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {'webdownload_id': 305},
              },
            );

        var polls = 0;
        var triggerError = false;
        final stalledSeen = Completer<void>();
        final bypassFlags = <String?>[];
        final logs = <String>[];
        final oldDebugPrint = debugPrint;
        debugPrint = (String? m, {int? wrapWidth}) => logs.add(m ?? '');
        addTearDown(() => debugPrint = oldDebugPrint);
        server.apiHandlers['webdl/mylist'] = (req) {
          polls++;
          bypassFlags.add(req.queryParameters['bypass_cache']);
          if (triggerError) {
            return const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {
                  'id': 305,
                  'name': 'stall-then-fail.zip',
                  'download_state': 'failed (Processing)',
                  'download_finished': true,
                  'download_present': false,
                  'progress': 1.0,
                  'download_speed': 0,
                  'eta': 0,
                  'error': null,
                  'files': <Object>[],
                },
              },
            );
          }
          if (polls >= 3 && !stalledSeen.isCompleted) {
            stalledSeen.complete();
          }
          return const FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {
                'id': 305,
                'name': 'stall-then-fail.zip',
                'download_state': 'stalled (no seeds)',
                'download_finished': false,
                'download_present': false,
                'progress': 0.4,
                'download_speed': 0,
                'eta': 0,
                'error': null,
                'files': <Object>[],
              },
            },
          );
        };

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );

        final job = await downloads.enqueue(
          title: 'Stall Then Fail',
          url: server.originalFileUrl('stall-then-fail.zip'),
          kind: 'direct',
        );

        // Wait for multiple stalled polls — must remain in torbox_fetching with stage == stalled
        await stalledSeen.future.timeout(const Duration(seconds: 5));
        expect(job.state, DownloadState.torboxFetching);
        expect(job.torboxStage, 'stalled');
        expect(job.torboxProgress, 0.4);
        expect(server.requestsTo('/hoster/stall-then-fail.zip'), isEmpty);

        // Now TorBox reports failure -> falls back automatically to original link
        triggerError = true;
        await waitForTerminalState(job);

        expect(job.state, DownloadState.done);
        expect(job.source, 'original');
        expect(job.fallbackReason, 'failed (Processing)');
        expect(await File(job.outPath!).readAsBytes(), origBytes);

        // Every status poll bypasses TorBox's response cache.
        expect(bypassFlags, isNotEmpty);
        expect(bypassFlags, everyElement('true'));

        // The fetch phase is logged: creation, then each state change once.
        expect(logs, contains(contains('torbox job created: webId=305')));
        expect(
          logs.where((l) => l.contains('stalled: "stalled (no seeds)"')),
          hasLength(1),
        );
        expect(logs, contains(contains('torbox fetch failed for webId=305')));
      },
    );
  });

  group('TorBox restarts and retries', () {
    test(
      'restart mid-fetch: polling resumes with persisted torboxId and no second create is sent',
      () async {
        const secretKey = 'restart-fetch-secret-key';
        await Settings.instance.set('torbox_api_key', secretKey);
        final cdnBytes = utf8.encode('completed-after-restart-mid-fetch');
        server.cdnFiles['resume-fetch.zip'] = cdnBytes;

        var ready = false;
        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {'webdownload_id': 401},
              },
            );
        server.apiHandlers['webdl/mylist'] = (req) {
          expect(req.queryParameters['id'], '401');
          return FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {
                'id': 401,
                'name': 'resume-fetch.zip',
                'download_state': ready ? 'completed' : 'downloading',
                'download_finished': ready,
                'download_present': ready,
                'progress': ready ? 1.0 : 0.5,
                'download_speed': ready ? 0 : 100000,
                'eta': ready ? 0 : 30,
                'error': null,
                'files': ready
                    ? [
                        {
                          'id': 0,
                          'name': 'resume-fetch.zip/resume-fetch.zip',
                          'short_name': 'resume-fetch.zip',
                          'size': cdnBytes.length,
                        },
                      ]
                    : <Object>[],
              },
            },
          );
        };
        server.apiHandlers['webdl/requestdl'] = (_) => FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data':
                '${server.cdnFileUrl('resume-fetch.zip')}?token=$secretKey',
          },
        );

        // Session 1: starts TorBox fetch and persists downloads.json
        final downloads1 = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(hours: 1),
        );
        final job1 = await downloads1.enqueue(
          title: 'Restart Fetch',
          url: server.originalFileUrl('resume-fetch.zip'),
          kind: 'direct',
        );
        await waitForState(job1, DownloadState.torboxFetching);

        // Verify persisted downloads.json has torboxId and never the key or a CDN link
        final persistedRaw =
            await File(p.join(tmp.path, 'downloads.json')).readAsString();
        expect(persistedRaw, contains('401'));
        expect(persistedRaw, isNot(contains(secretKey)));
        expect(persistedRaw, isNot(contains('/cdn/')));

        // Simulate app restart: new Downloads instance, clear requests, mark TorBox ready
        server.clearRequests();
        ready = true;
        final downloads2 = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );
        await downloads2.init();
        expect(downloads2.jobs, hasLength(1));
        expect(downloads2.jobs.first.torboxId, 401);
        await waitForTerminalState(downloads2.jobs.first);

        expect(downloads2.jobs.first.state, DownloadState.done);
        expect(downloads2.jobs.first.source, 'torbox');
        expect(
          await File(downloads2.jobs.first.outPath!).readAsBytes(),
          cdnBytes,
        );
        // Crucial: NO second createwebdownload was sent after restart!
        expect(server.requestsTo('/v1/api/webdl/createwebdownload'), isEmpty);
        expect(server.requestsTo('/v1/api/webdl/mylist'), isNotEmpty);
      },
    );

    test(
      'restart mid-download from TorBox: requests fresh link and sends Range, working when Range is honoured and when ignored',
      () async {
        const secretKey = 'restart-dl-secret-key';
        await Settings.instance.set('torbox_api_key', secretKey);
        final payload = List<int>.generate(128, (i) => i);
        server.cdnFiles['tb-resume.bin'] = payload;
        server.cdnFiles['tb-norange.bin'] = payload;

        server.apiHandlers['webdl/mylist'] = (req) {
          final id = int.parse(req.queryParameters['id']!);
          final name = id == 402 ? 'tb-resume.bin' : 'tb-norange.bin';
          return FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {
                'id': id,
                'name': name,
                'download_state': 'cached',
                'download_finished': true,
                'download_present': true,
                'progress': 1.0,
                'files': [
                  {
                    'id': 3,
                    'name': '$name/$name',
                    'short_name': name,
                    'size': payload.length,
                  },
                ],
              },
            },
          );
        };
        server.apiHandlers['webdl/requestdl'] = (req) {
          final id = int.parse(req.queryParameters['web_id']!);
          final name = id == 402 ? 'tb-resume.bin' : 'tb-norange.bin';
          return FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': '${server.cdnFileUrl(name)}?token=$secretKey',
            },
          );
        };

        // 1. Fake honours Range (206 Partial Content)
        server.rangeSupported = true;
        await File(
          p.join(tmp.path, 'tb-resume.bin.part'),
        ).writeAsBytes(payload.sublist(0, 40));
        await File(p.join(tmp.path, 'downloads.json')).writeAsString(
          jsonEncode([
            {
              'id': '402',
              'title': 'TB Resume',
              'url': server.originalFileUrl('tb-resume.bin'),
              'kind': 'direct',
              'fileName': 'tb-resume.bin',
              'source': 'torbox',
              'torboxId': 402,
              'state': 'waiting',
            },
          ]),
        );

        final downloads1 = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );
        await downloads1.init();
        await waitForTerminalState(downloads1.jobs.first);

        expect(downloads1.jobs.first.state, DownloadState.done);
        expect(downloads1.jobs.first.source, 'torbox');
        expect(
          await File(p.join(tmp.path, 'tb-resume.bin')).readAsBytes(),
          payload,
        );
        expect(server.requestsTo('/v1/api/webdl/createwebdownload'), isEmpty);
        expect(server.requestsTo('/v1/api/webdl/requestdl'), hasLength(1));
        expect(
          server.requestsTo('/cdn/tb-resume.bin').single.headers['range'],
          'bytes=40-',
        );

        // 2. Fake ignores Range (returns 200 with full bytes)
        server.rangeSupported = false;
        server.clearRequests();
        await File(
          p.join(tmp.path, 'tb-norange.bin.part'),
        ).writeAsBytes(payload.sublist(0, 25));
        await File(p.join(tmp.path, 'downloads.json')).writeAsString(
          jsonEncode([
            {
              'id': '403',
              'title': 'TB No Range',
              'url': server.originalFileUrl('tb-norange.bin'),
              'kind': 'direct',
              'fileName': 'tb-norange.bin',
              'source': 'torbox',
              'torboxId': 403,
              'state': 'waiting',
            },
          ]),
        );

        final downloads2 = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );
        await downloads2.init();
        await waitForTerminalState(downloads2.jobs.first);

        expect(downloads2.jobs.first.state, DownloadState.done);
        expect(downloads2.jobs.first.source, 'torbox');
        expect(
          await File(p.join(tmp.path, 'tb-norange.bin')).readAsBytes(),
          payload,
        );
        expect(server.requestsTo('/v1/api/webdl/createwebdownload'), isEmpty);
        expect(server.requestsTo('/v1/api/webdl/requestdl'), hasLength(1));
        expect(
          server.requestsTo('/cdn/tb-norange.bin').single.headers['range'],
          'bytes=25-',
        );
      },
    );

    test(
      'failed job does not delete TorBox entry, and retry tries TorBox again reusing torboxId',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        final cdnBytes = utf8.encode('succeeded-on-retry');

        // First attempt: TorBox CDN file is missing (404) AND original hoster is missing (404) -> job fails
        server.apiHandlers['webdl/createwebdownload'] = (_) =>
            const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {'webdownload_id': 404},
              },
            );
        server.apiHandlers['webdl/mylist'] = (_) => const FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'ok',
            'data': {
              'id': 404,
              'name': 'retry-game.zip',
              'download_state': 'cached',
              'download_finished': true,
              'download_present': true,
              'progress': 1.0,
              'files': [
                {
                  'id': 0,
                  'name': 'retry-game.zip/retry-game.zip',
                  'short_name': 'retry-game.zip',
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
            'data': server.cdnFileUrl('retry-game.zip'),
          },
        );

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );
        final job = await downloads.enqueue(
          title: 'Retry Game',
          url: server.originalFileUrl('retry-game.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(job);

        expect(job.state, DownloadState.failed);
        expect(job.torboxId, 404);
        // Failed job MUST NOT send a delete to TorBox
        expect(server.requestsTo('/v1/api/webdl/controlwebdownload'), isEmpty);

        // Now TorBox CDN is healthy -> retry reuses torboxId 404 without a second create
        server.clearRequests();
        server.cdnFiles['retry-game.zip'] = cdnBytes;
        downloads.retry(job);
        await waitForTerminalState(job);

        expect(job.state, DownloadState.done);
        expect(job.source, 'torbox');
        expect(await File(job.outPath!).readAsBytes(), cdnBytes);
        expect(server.requestsTo('/v1/api/webdl/createwebdownload'), isEmpty);
        expect(server.requestsTo('/v1/api/webdl/requestdl'), hasLength(1));
        expect(server.requestsTo('/v1/api/webdl/controlwebdownload'), hasLength(1));
      },
    );

    test(
      'TorBox fetch failure clears torboxId so retry creates a fresh TorBox entry',
      () async {
        await Settings.instance.set('torbox_api_key', 'secret-key-123');
        final cdnBytes = utf8.encode('fresh-torbox-entry-after-fetch-fail');

        var createCount = 0;
        server.apiHandlers['webdl/createwebdownload'] = (_) {
          createCount++;
          return FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {'webdownload_id': createCount == 1 ? 405 : 406},
            },
          );
        };

        var poll405 = 0;
        server.apiHandlers['webdl/mylist'] = (req) {
          final id = int.parse(req.queryParameters['id']!);
          if (id == 405) {
            poll405++;
            if (poll405 == 1) {
              return const FakeJsonResponse(
                body: {
                  'success': true,
                  'error': null,
                  'detail': 'ok',
                  'data': {
                    'id': 405,
                    'name': 'retry-fetch-fail.zip',
                    'download_state': 'downloading',
                    'download_finished': false,
                    'download_present': false,
                    'progress': 0.2,
                    'download_speed': 1000,
                    'eta': 60,
                    'error': null,
                    'files': <Object>[],
                  },
                },
              );
            }
            // Fetch fails with empty error and empty download_state -> default fallback reason
            return const FakeJsonResponse(
              body: {
                'success': true,
                'error': null,
                'detail': 'ok',
                'data': {
                  'id': 405,
                  'name': 'retry-fetch-fail.zip',
                  'download_state': '',
                  'download_finished': true,
                  'download_present': false,
                  'progress': 1.0,
                  'error': null,
                  'files': <Object>[],
                },
              },
            );
          }
          // Fresh webId 406 succeeds
          return FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': {
                'id': 406,
                'name': 'retry-fetch-fail.zip',
                'download_state': 'cached',
                'download_finished': true,
                'download_present': true,
                'progress': 1.0,
                'error': null,
                'files': [
                  {
                    'id': 0,
                    'name': 'retry-fetch-fail.zip/retry-fetch-fail.zip',
                    'short_name': 'retry-fetch-fail.zip',
                    'size': cdnBytes.length,
                  },
                ],
              },
            },
          );
        };
        server.apiHandlers['webdl/requestdl'] = (req) {
          expect(req.queryParameters['web_id'], '406');
          return FakeJsonResponse(
            body: {
              'success': true,
              'error': null,
              'detail': 'ok',
              'data': server.cdnFileUrl('retry-fetch-fail.zip'),
            },
          );
        };

        final downloads = Downloads(
          downloadsDir: tmp,
          torbox: TorBoxClient(baseUrl: server.apiBase),
          torboxPollInterval: const Duration(milliseconds: 20),
        );

        // First attempt: TorBox fetch fails AND original hoster is 404 -> job fails.
        final job = await downloads.enqueue(
          title: 'Retry Fetch Fail',
          url: server.originalFileUrl('retry-fetch-fail.zip'),
          kind: 'direct',
        );
        await waitForTerminalState(job);

        expect(job.state, DownloadState.failed);
        expect(job.torboxId, isNull);
        expect(job.fallbackReason, 'TorBox fetch failed');

        // Retry must create a fresh TorBox download (406), not reuse permanently failed 405.
        server.clearRequests();
        server.cdnFiles['retry-fetch-fail.zip'] = cdnBytes;
        downloads.retry(job);
        await waitForTerminalState(job);

        expect(job.state, DownloadState.done);
        expect(job.source, 'torbox');
        expect(await File(job.outPath!).readAsBytes(), cdnBytes);
        expect(server.requestsTo('/v1/api/webdl/createwebdownload'), hasLength(1));
        expect(
          server.requestsTo('/v1/api/webdl/mylist').every(
            (r) => r.queryParameters['id'] == '406',
          ),
          isTrue,
        );
      },
    );
  });
}
