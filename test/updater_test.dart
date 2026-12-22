import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/updater.dart';
import 'package:smpico/i18n.dart';
import 'package:smpico/theme.dart';
import 'package:smpico/widgets/update_dialog.dart';

class _ReleaseAdapter implements HttpClientAdapter {
  _ReleaseAdapter(this.tag, {this.zipOnly = false});

  final String tag;
  final bool zipOnly;
  int releaseRequests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final url = options.uri.toString();
    if (url.contains('/releases/permalink/latest')) {
      releaseRequests++;
      final asset = updateAssetName(
        Platform.operatingSystem,
        Abi.current().toString(),
      );
      final offered = zipOnly && asset != null
          ? asset.replaceFirst('.tar.gz', '.zip')
          : asset;
      final body = jsonEncode({
        'tag_name': tag,
        'description': 'release notes',
        '_links': {'self': 'https://gitlab.example/release'},
        'assets': {
          'links': [
            {
              'name': offered,
              'direct_asset_url': 'https://assets.example/$offered',
            },
            {
              'name': 'SHA256SUMS.txt',
              'direct_asset_url': 'https://assets.example/SHA256SUMS.txt',
            },
          ],
        },
      });
      return ResponseBody.fromString(
        body,
        200,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    }
    if (url == 'https://assets.example/SHA256SUMS.txt') {
      final asset = updateAssetName(
        Platform.operatingSystem,
        Abi.current().toString(),
      );
      final offered = zipOnly && asset != null
          ? asset.replaceFirst('.tar.gz', '.zip')
          : asset;
      return ResponseBody.fromString('${'a' * 64}  $offered\n', 200);
    }
    return ResponseBody.fromString('missing', 404);
  }

  @override
  void close({bool force = false}) {}
}

Dio _releaseDio(_ReleaseAdapter adapter) {
  final dio = Dio();
  dio.httpClientAdapter = adapter;
  return dio;
}

void main() {
  test('isNewerVersion compares semantic versions', () {
    expect(isNewerVersion('1.2.5', '1.2.4'), isTrue);
    expect(isNewerVersion('1.3.0', '1.2.9'), isTrue);
    expect(isNewerVersion('2.0.0', '1.9.9'), isTrue);
    expect(isNewerVersion('1.2.4', '1.2.4'), isFalse);
    expect(isNewerVersion('1.2.3', '1.2.4'), isFalse);
    expect(isNewerVersion('1.2', '1.2.1'), isFalse);
    expect(isNewerVersion('1.2.1', '1.2'), isTrue);
  });

  test('updateAssetName picks the release artifact for each platform', () {
    expect(updateAssetName('android', 'android_arm64'), 'smpico-android.apk');
    expect(
      updateAssetName('windows', 'windows_x64'),
      'smpico-windows-x86_64.zip',
    );
    expect(
      updateAssetName('windows', 'windows_arm64'),
      'smpico-windows-arm64.zip',
    );
    expect(updateAssetName('linux', 'linux_x64'), 'smpico-linux-x86_64.tar.gz');
    expect(
      updateAssetName('linux', 'linux_arm64'),
      'smpico-linux-arm64.tar.gz',
    );
    expect(updateAssetName('macos', 'macos_arm64'), 'smpico-macos-arm64.zip');
    expect(updateAssetName('fuchsia', 'fuchsia_x64'), isNull);
  });

  test('parseSha256Sums reads coreutils checksum output', () {
    final sums = parseSha256Sums('''
a665a45920422f9d417e4867efdc4fb8a04a1f3fff1fa07e998e86f7f7a27ae3  smpico-linux-x86_64.tar.gz
b5bb9d8014a0f9b1d61e21e796d78dccdf1352f23cd32812f4850b878ae4944c *smpico-android.apk
not a checksum
''');
    expect(
      sums['smpico-linux-x86_64.tar.gz'],
      'a665a45920422f9d417e4867efdc4fb8a04a1f3fff1fa07e998e86f7f7a27ae3',
    );
    expect(
      sums['smpico-android.apk'],
      'b5bb9d8014a0f9b1d61e21e796d78dccdf1352f23cd32812f4850b878ae4944c',
    );
    expect(sums, hasLength(2));
  });

  test('update scripts wait for the app process and quote paths', () {
    final linux = buildLinuxUpdateScript(
      processId: 42,
      sourceDir: "/tmp/new files/it's here",
      targetDir: '/opt/smpico',
      executable: '/opt/smpico/smpico',
    );
    expect(linux, contains('kill -0 42'));
    expect(linux, contains("'\\''"));
    expect(linux, contains('nohup'));

    final windows = buildWindowsUpdateScript(
      processId: 42,
      sourceDir: "C:\\Temp\\it's new",
      targetDir: 'C:\\Apps\\SMPico',
      executable: 'C:\\Apps\\SMPico\\smpico.exe',
    );
    expect(windows, contains('\$processId = 42'));
    expect(windows, contains("it''s new"));
    expect(windows, contains('Copy-Item'));

    final mac = buildMacUpdateScript(
      processId: 42,
      sourceApp: '/tmp/files/smpico.app',
      targetApp: '/Applications/smpico.app',
      backupApp: '/tmp/updater/smpico-old.app',
    );
    expect(mac, contains('kill -0 42'));
    expect(mac, contains('cp -R'));
    expect(mac, contains('open'));
  });

  test('check selects the platform asset and its checksum', () async {
    final oldVersion = Updater.appVersion;
    Updater.appVersion = '1.0.0';
    addTearDown(() => Updater.appVersion = oldVersion);
    final adapter = _ReleaseAdapter('v9.9.9');
    final updater = Updater.forTesting(_releaseDio(adapter));

    await updater.check();

    final expectedAsset = updateAssetName(
      Platform.operatingSystem,
      Abi.current().toString(),
    );
    expect(adapter.releaseRequests, 1);
    expect(updater.stage, UpdateStage.available);
    expect(updater.available?.version, '9.9.9');
    expect(updater.available?.assetName, expectedAsset);
    expect(updater.available?.url, 'https://assets.example/$expectedAsset');
    expect(updater.available?.sha256, 'a' * 64);
    expect(updater.available?.releaseUrl, 'https://gitlab.example/release');
  });

  test('check falls back to the Linux zip package', () async {
    if (!Platform.isLinux) return;
    final oldVersion = Updater.appVersion;
    Updater.appVersion = '1.0.0';
    addTearDown(() => Updater.appVersion = oldVersion);
    final updater = Updater.forTesting(
      _releaseDio(_ReleaseAdapter('v9.9.9', zipOnly: true)),
    );

    await updater.check();

    expect(updater.available?.assetName, endsWith('.zip'));
    expect(updater.available?.sha256, 'a' * 64);
  });

  testWidgets('update dialog asks before downloading', (tester) async {
    I18n.instance.setLang(AppLang.en);
    final updater = Updater.instance;
    updater.available = UpdateInfo(
      '9.9.9',
      0,
      '',
      'https://assets.example/smpico-linux-x86_64.tar.gz',
      '',
      'smpico-linux-x86_64.tar.gz',
      'https://gitlab.example/release',
    );
    updater.stage = UpdateStage.available;
    addTearDown(() {
      updater.available = null;
      updater.stage = UpdateStage.idle;
      updater.error = null;
      updater.errorKey = null;
      updater.downloadProgress = 0;
    });

    await tester.pumpWidget(
      TranslationProvider(
        child: MaterialApp(
          theme: buildEZTheme(),
          home: const Scaffold(body: UpdateDialog()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('SMPico 9.9.9 is available'), findsOneWidget);
    expect(find.text('Download and install'), findsOneWidget);
    expect(find.text('Later'), findsOneWidget);
    expect(find.text('View release'), findsOneWidget);
  });

  test('check stays idle when the installed version is current', () async {
    final oldVersion = Updater.appVersion;
    Updater.appVersion = '9.9.9';
    addTearDown(() => Updater.appVersion = oldVersion);
    final adapter = _ReleaseAdapter('v9.9.9');
    final updater = Updater.forTesting(_releaseDio(adapter));

    await updater.check();

    expect(updater.stage, UpdateStage.idle);
    expect(updater.available, isNull);
  });
}
