import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/catalog.dart';
import 'package:smpico/core/torbox.dart';

import 'helpers/fake_torbox_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  HttpOverrides? previousOverrides;
  late FakeTorBoxServer server;

  setUpAll(() {
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
  });

  tearDownAll(() {
    HttpOverrides.global = previousOverrides;
  });

  setUp(() async {
    server = await FakeTorBoxServer.start();
  });

  tearDown(() async {
    await server.close();
  });

  test(
    'batched checkCached returns exactly cached supported links keyed by lowercase MD5 and caches for session',
    () async {
      final cachedUrl = server.originalFileUrl('cached-game.zip');
      final missUrl = server.originalFileUrl('miss-game.zip');
      final unsupportedUrl = 'https://sberdisk.ru/s/unsupported-123';

      final expectedCachedHash = md5
          .convert(utf8.encode(cachedUrl))
          .toString()
          .toLowerCase();
      final expectedMissHash = md5
          .convert(utf8.encode(missUrl))
          .toString()
          .toLowerCase();

      server.apiHandlers['webdl/checkcached'] = (req) {
        final rawHashes = (req.queryParameters['hash'] ?? '')
            .split(',')
            .where((h) => h.isNotEmpty)
            .toSet();
        expect(req.headers['authorization'], 'Bearer test-key-123');
        expect(rawHashes, {expectedCachedHash, expectedMissHash});
        return FakeJsonResponse(
          body: {
            'success': true,
            'error': null,
            'detail': 'Web download cache checked successfully.',
            'data': [
              {
                'name': 'cached-game.zip',
                'size': 12345,
                'hash': expectedCachedHash,
              },
            ],
          },
        );
      };

      final client = TorBoxClient(baseUrl: server.apiBase);
      final first = await client.checkCached(
        [cachedUrl, missUrl, unsupportedUrl],
        apiKey: 'test-key-123',
      );

      expect(first.isOk, isTrue);
      expect(first.data, {cachedUrl});
      expect(client.isCached(cachedUrl), isTrue);
      expect(client.isCached(missUrl), isFalse);
      expect(client.isCached(unsupportedUrl), isFalse);
      expect(client.cachedUrls, {cachedUrl});
      expect(server.requestsTo('/v1/api/webdl/checkcached'), hasLength(1));

      // Second call for the same URLs uses the in-memory session cache.
      final second = await client.checkCached(
        [cachedUrl, missUrl, unsupportedUrl],
        apiKey: 'test-key-123',
      );
      expect(second.isOk, isTrue);
      expect(second.data, {cachedUrl});
      expect(server.requestsTo('/v1/api/webdl/checkcached'), hasLength(1));
    },
  );

  test(
    'checkCached handles null data, unreachable server, and key rejection gracefully',
    () async {
      final u1 = server.originalFileUrl('empty-cache.zip');
      server.apiHandlers['webdl/checkcached'] = (_) => const FakeJsonResponse(
        body: {
          'success': true,
          'error': null,
          'detail': 'No cached items.',
          'data': null,
        },
      );

      final client = TorBoxClient(baseUrl: server.apiBase);
      final emptyRes = await client.checkCached([u1], apiKey: 'good-key');
      expect(emptyRes.isOk, isTrue);
      expect(emptyRes.data, isEmpty);

      // BAD_TOKEN pauses subsequent cache checks for that same key without
      // poisoning the session cache.
      final u2 = server.originalFileUrl('bad-key-check.zip');
      server.apiHandlers['webdl/checkcached'] = (_) => const FakeJsonResponse(
        statusCode: 401,
        body: {
          'success': false,
          'error': 'BAD_TOKEN',
          'detail': 'Invalid token',
          'data': null,
        },
      );
      server.clearRequests();
      final bad1 = await client.checkCached([u2], apiKey: 'bad-key');
      expect(bad1.outcome, TorBoxOutcome.keyUnusable);
      expect(server.requestsTo('/v1/api/webdl/checkcached'), hasLength(1));

      final bad2 = await client.checkCached([u2], apiKey: 'bad-key');
      expect(bad2.outcome, TorBoxOutcome.keyUnusable);
      expect(server.requestsTo('/v1/api/webdl/checkcached'), hasLength(1));

      // Unreachable TorBox never throws.
      final deadClient = TorBoxClient(baseUrl: 'http://127.0.0.1:1/v1/api/');
      final deadRes = await deadClient.checkCached(
        ['https://drive.google.com/file/d/abc/view'],
        apiKey: 'good-key',
      );
      expect(deadRes.isOk, isTrue);
      expect(deadRes.data, isEmpty);
    },
  );

  group('Game.bestDownloadLinkFor', () {
    Game makeGame(List<GameLink> links) {
      final g = Game.fromRow({
        'id': 1,
        'slug': 'beat-saber',
        'title': 'Beat Saber',
        'sheet_title': 'Beat Saber',
        'hints': '{}',
      });
      g.links = links;
      return g;
    }

    GameLink makeLink({
      required int pos,
      required String kind,
      required String url,
      String status = 'ok',
    }) => GameLink.fromRow({
      'pos': pos,
      'kind': kind,
      'label': '$kind-$pos',
      'url': url,
      'status': status,
      'size': 1024,
      'is_folder': 0,
    });

    test('without cache info returns first ok cloud link unchanged', () {
      final yandex = makeLink(
        pos: 0,
        kind: 'yandex',
        url: 'https://disk.yandex.ru/d/aaa',
      );
      final gdrive = makeLink(
        pos: 1,
        kind: 'gdrive',
        url: 'https://drive.google.com/file/d/bbb/view',
      );
      final g = makeGame([yandex, gdrive]);

      expect(g.bestDownloadLink?.url, yandex.url);
      expect(g.bestDownloadLinkFor()?.url, yandex.url);
    });

    test('prefers a cache-hit link among ok cloud links', () {
      final yandex = makeLink(
        pos: 0,
        kind: 'yandex',
        url: 'https://disk.yandex.ru/d/aaa',
      );
      final gdrive = makeLink(
        pos: 1,
        kind: 'gdrive',
        url: 'https://drive.google.com/file/d/bbb/view',
      );
      final g = makeGame([yandex, gdrive]);

      expect(
        g.bestDownloadLinkFor(cachedUrls: {gdrive.url})?.url,
        gdrive.url,
      );
    });

    test('ignores cache-hit links that are not ok or not cloud links', () {
      final deadGdrive = makeLink(
        pos: 0,
        kind: 'gdrive',
        url: 'https://drive.google.com/file/d/dead/view',
        status: 'dead',
      );
      final tg = makeLink(
        pos: 1,
        kind: 'tg',
        url: 'https://t.me/channel/123',
        status: 'ok',
      );
      final okYandex = makeLink(
        pos: 2,
        kind: 'yandex',
        url: 'https://disk.yandex.ru/d/ok',
        status: 'ok',
      );
      final g = makeGame([deadGdrive, tg, okYandex]);

      expect(
        g.bestDownloadLinkFor(cachedUrls: {deadGdrive.url, tg.url})?.url,
        okYandex.url,
      );
    });
  });
}
