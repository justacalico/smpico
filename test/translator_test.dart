import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/translator.dart';

class _Fake implements TranslationBackend {
  @override
  final String id;
  @override
  int get maxChunk => 100000;
  final String Function(String) fn;
  int calls = 0;
  final targets = <String>[];
  _Fake(this.id, this.fn);

  @override
  Future<String> translate(String text, String target) async {
    calls++;
    targets.add(target);
    return fn(text);
  }
}

_Fake _failing(String id) =>
    _Fake(id, (_) => throw Exception('provider $id is down'));

void main() {
  group('needsTranslation', () {
    test('Cyrillic and CJK need translating', () {
      expect(Translator.needsTranslation('Экшн'), isTrue);
      expect(Translator.needsTranslation('это VR-симуляция'), isTrue);
      expect(Translator.needsTranslation('射击游戏'), isTrue);
    });

    test('English, numbers and symbols do not', () {
      expect(Translator.needsTranslation('Border Patrol VR'), isFalse);
      expect(Translator.needsTranslation('237 MB · v1.2'), isFalse);
      expect(Translator.needsTranslation(''), isFalse);
      expect(Translator.needsTranslation('   '), isFalse);
    });

    test('a few foreign letters inside English text are ignored', () {
      expect(
        Translator.needsTranslation(
          'A long English description of the game with one word: игра',
        ),
        isFalse,
      );
    });
  });

  group('needsTranslation into other languages', () {
    test('Russian target: Russian text stays, English and Chinese go', () {
      expect(Translator.needsTranslation('это VR-симуляция', 'ru'), isFalse);
      expect(Translator.needsTranslation('A shooter game', 'ru'), isTrue);
      expect(Translator.needsTranslation('射击游戏', 'ru'), isTrue);
    });

    test('Chinese target: Chinese text stays, others go', () {
      expect(Translator.needsTranslation('射击游戏', 'zh-CN'), isFalse);
      expect(Translator.needsTranslation('Экшн', 'zh-CN'), isTrue);
      expect(Translator.needsTranslation('A shooter game', 'zh-CN'), isTrue);
    });
  });

  group('chunkText', () {
    test('short text stays whole', () {
      expect(chunkText('hello', 100), ['hello']);
    });

    test('splits on paragraph, then sentence, never past the limit', () {
      final text = 'Первое предложение. Второе предложение.\nТретий абзац.';
      final chunks = chunkText(text, 25);
      expect(chunks.every((c) => c.length <= 25), isTrue);
      expect(chunks.join(), text);
    });

    test('hard-splits a single oversized word', () {
      final chunks = chunkText('a' * 50, 20);
      expect(chunks.map((c) => c.length), [20, 20, 10]);
    });
  });

  group('provider response parsing', () {
    test('google gtx joins the segments', () {
      const body =
          '[[["Hello ","Привет ",null,null,10],["world","мир",null,null,10]],null,"ru"]';
      expect(GoogleTranslateProvider.parse(body), 'Hello world');
    });

    test('mymemory reads translatedText and rejects quota errors', () {
      expect(
        MyMemoryProvider.parse({
          'responseStatus': 200,
          'responseData': {'translatedText': 'Hello'},
        }),
        'Hello',
      );
      expect(
        () => MyMemoryProvider.parse({
          'responseStatus': 429,
          'responseData': {'translatedText': 'QUERY LENGTH LIMIT'},
        }),
        throwsException,
      );
    });

    test('libretranslate reads translatedText', () {
      expect(
        LibreTranslateProvider.parse({'translatedText': 'Hello'}),
        'Hello',
      );
    });
  });

  group('Translator', () {
    late Directory tmp;
    late File cacheFile;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('smpico-translator');
      cacheFile = File('${tmp.path}/translations.json');
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('translates with the first provider', () async {
      final a = _Fake('a', (s) => 'A:$s');
      final b = _Fake('b', (s) => 'B:$s');
      final tr = Translator(providers: () => [a, b], cacheFile: cacheFile);
      expect(await tr.translate('Экшн'), 'A:Экшн');
      expect(b.calls, 0);
    });

    test('falls back to the next provider when one fails', () async {
      final b = _Fake('b', (s) => 'B:$s');
      final tr = Translator(
        providers: () => [_failing('a'), b],
        cacheFile: cacheFile,
      );
      expect(await tr.translate('Экшн'), 'B:Экшн');
    });

    test('returns null when every provider fails', () async {
      final tr = Translator(
        providers: () => [_failing('a'), _failing('b')],
        cacheFile: cacheFile,
      );
      expect(await tr.translate('Экшн'), isNull);
    });

    test('does not call providers for text that is already English', () async {
      final a = _Fake('a', (s) => 'A:$s');
      final tr = Translator(providers: () => [a], cacheFile: cacheFile);
      expect(await tr.translate('Border Patrol'), 'Border Patrol');
      expect(a.calls, 0);
    });

    test('caches in memory and exposes it synchronously', () async {
      final a = _Fake('a', (s) => 'A:$s');
      final tr = Translator(providers: () => [a], cacheFile: cacheFile);
      expect(tr.cached('Экшн'), isNull);
      await tr.translate('Экшн');
      await tr.translate('Экшн');
      expect(a.calls, 1);
      expect(tr.cached('Экшн'), 'A:Экшн');
    });

    test('concurrent requests for the same text share one call', () async {
      final a = _Fake('a', (s) => 'A:$s');
      final tr = Translator(providers: () => [a], cacheFile: cacheFile);
      final r = await Future.wait<String?>([
        tr.translate('Экшн'),
        tr.translate('Экшн'),
      ]);
      expect(r, ['A:Экшн', 'A:Экшн']);
      expect(a.calls, 1);
    });

    test('failures are not cached, so a later retry can succeed', () async {
      var up = false;
      final a = _Fake('a', (s) => up ? 'A:$s' : throw Exception('down'));
      final tr = Translator(providers: () => [a], cacheFile: cacheFile);
      expect(await tr.translate('Экшн'), isNull);
      up = true;
      expect(await tr.translate('Экшн'), 'A:Экшн');
    });

    test('persists across instances', () async {
      final a = _Fake('a', (s) => 'A:$s');
      final first = Translator(providers: () => [a], cacheFile: cacheFile);
      await first.translate('Экшн');
      await first.flush();

      final b = _Fake('b', (s) => 'B:$s');
      final second = Translator(providers: () => [b], cacheFile: cacheFile);
      await second.load();
      expect(second.cached('Экшн'), 'A:Экшн');
      expect(await second.translate('Экшн'), 'A:Экшн');
      expect(b.calls, 0);
    });

    test('a corrupt cache file is ignored', () async {
      cacheFile.writeAsStringSync('{not json');
      final tr = Translator(
        providers: () => [_Fake('a', (s) => 'A:$s')],
        cacheFile: cacheFile,
      );
      await tr.load();
      expect(await tr.translate('Экшн'), 'A:Экшн');
    });

    test('translates into the target language and caches per language', () async {
      var lang = 'ru';
      final a = _Fake('a', (s) => 'A:$s');
      final tr = Translator(
        providers: () => [a],
        cacheFile: cacheFile,
        target: () => lang,
      );
      expect(await tr.translate('Экшн'), 'Экшн'); // already Russian
      expect(await tr.translate('A shooter'), 'A:A shooter');
      expect(a.targets, ['ru']);

      lang = 'zh-CN';
      expect(tr.cached('A shooter'), isNull); // the Russian one doesn't count
      expect(await tr.translate('A shooter'), 'A:A shooter');
      expect(await tr.translate('Экшн'), 'A:Экшн');
      expect(a.targets, ['ru', 'zh-CN', 'zh-CN']);
    });

    test('libretranslate gets zh for Chinese', () {
      expect(LibreTranslateProvider.libreCode('zh-CN'), 'zh');
      expect(LibreTranslateProvider.libreCode('ru'), 'ru');
    });

    test('translates long text in chunks and rejoins them', () async {
      final a = _Fake('a', (s) => s.toUpperCase());
      final tr = Translator(
        providers: () => [a],
        cacheFile: cacheFile,
        maxChunk: 20,
      );
      const text = 'Первое предложение. Второе предложение.';
      expect(await tr.translate(text), text.toUpperCase());
      expect(a.calls, greaterThan(1));
    });
  });
}
