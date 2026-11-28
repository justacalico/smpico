import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smpico/core/downloads.dart';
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
}
