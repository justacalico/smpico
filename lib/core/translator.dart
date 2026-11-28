import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'log.dart';
import 'paths.dart';
import '../i18n.dart';
import '../settings.dart';

/// One free translation backend. Throws on any failure so the
/// [Translator] can fall through to the next one.
abstract class TranslationBackend {
  String get id;

  /// Longest text (in characters) this backend accepts in one request.
  int get maxChunk;

  /// Translate [text] into [target], an interface language code such as
  /// `en`, `ru` or `zh-CN`; the source language is detected.
  Future<String> translate(String text, String target);
}

Dio _newDio() => Dio(
  BaseOptions(
    connectTimeout: const Duration(seconds: 8),
    receiveTimeout: const Duration(seconds: 15),
    responseType: ResponseType.plain,
    validateStatus: (s) => s != null && s >= 200 && s < 300,
  ),
);

Map<String, dynamic> _asMap(Object? v) {
  final m = v is String ? jsonDecode(v) : v;
  if (m is Map<String, dynamic>) return m;
  throw Exception('unexpected response shape');
}

/// Google Translate's unofficial keyless "gtx" endpoint. No account, no
/// quota to speak of, but undocumented, so it may change without notice.
class GoogleTranslateProvider implements TranslationBackend {
  GoogleTranslateProvider([Dio? dio]) : _dio = dio ?? _newDio();
  final Dio _dio;

  @override
  String get id => 'google';

  @override
  int get maxChunk => 1500;

  @override
  Future<String> translate(String text, String target) async {
    final r = await _dio.post<String>(
      'https://translate.googleapis.com/translate_a/single',
      queryParameters: {
        'client': 'gtx',
        'sl': 'auto',
        'tl': target,
        'dt': 't',
      },
      data: {'q': text},
      options: Options(contentType: Headers.formUrlEncodedContentType),
    );
    return parse(r.data ?? '');
  }

  static String parse(String body) {
    final j = jsonDecode(body);
    if (j is! List || j.isEmpty || j[0] is! List) {
      throw Exception('unexpected google response');
    }
    final out = StringBuffer();
    for (final seg in j[0] as List) {
      if (seg is List && seg.isNotEmpty && seg[0] is String) {
        out.write(seg[0]);
      }
    }
    if (out.isEmpty) throw Exception('empty google translation');
    return out.toString();
  }
}

/// MyMemory's public API. Keyless, with a daily free-usage cap and a
/// 500-byte limit per request (Cyrillic is 2 bytes per letter).
class MyMemoryProvider implements TranslationBackend {
  MyMemoryProvider([Dio? dio]) : _dio = dio ?? _newDio();
  final Dio _dio;

  @override
  String get id => 'mymemory';

  @override
  int get maxChunk => 240;

  @override
  Future<String> translate(String text, String target) async {
    final r = await _dio.get<String>(
      'https://api.mymemory.translated.net/get',
      queryParameters: {'q': text, 'langpair': 'autodetect|$target'},
    );
    return parse(_asMap(r.data));
  }

  static String parse(Map<String, dynamic> j) {
    final status = int.tryParse('${j['responseStatus']}') ?? 0;
    final data = j['responseData'];
    final out = data is Map ? data['translatedText'] : null;
    if (status != 200 || out is! String || out.isEmpty) {
      throw Exception('mymemory failed (status $status)');
    }
    return out;
  }
}

/// A LibreTranslate server at a user-supplied address — typically a
/// self-hosted one, since public instances want an API key.
class LibreTranslateProvider implements TranslationBackend {
  LibreTranslateProvider(this.baseUrl, [Dio? dio]) : _dio = dio ?? _newDio();
  final String baseUrl;
  final Dio _dio;

  @override
  String get id => 'libre';

  @override
  int get maxChunk => 2000;

  @override
  Future<String> translate(String text, String target) async {
    final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final r = await _dio.post<String>(
      '$base/translate',
      data: {
        'q': text,
        'source': 'auto',
        'target': libreCode(target),
        'format': 'text',
      },
      options: Options(contentType: Headers.jsonContentType),
    );
    return parse(_asMap(r.data));
  }

  /// LibreTranslate names Chinese plain `zh`, not `zh-CN`.
  static String libreCode(String target) =>
      target.startsWith('zh') ? 'zh' : target;

  static String parse(Map<String, dynamic> j) {
    final out = j['translatedText'];
    if (out is! String || out.isEmpty) {
      throw Exception('unexpected libretranslate response');
    }
    return out;
  }
}

/// Splits [text] into pieces of at most [max] characters, preferring to cut
/// at a line break, then a sentence end, then a space. Joining the result
/// gives back exactly [text].
List<String> chunkText(String text, int max) {
  final out = <String>[];
  var rest = text;
  final sentenceEnd = RegExp(r'[.!?。！？]');
  while (rest.length > max) {
    final window = rest.substring(0, max);
    var cut = window.lastIndexOf('\n');
    if (cut <= 0) {
      cut = -1;
      for (final m in sentenceEnd.allMatches(window)) {
        cut = m.end - 1;
      }
    }
    if (cut <= 0) cut = window.lastIndexOf(' ');
    final at = cut <= 0 ? max : cut + 1;
    out.add(rest.substring(0, at));
    rest = rest.substring(at);
  }
  if (rest.isNotEmpty || out.isEmpty) out.add(rest);
  return out;
}

/// Lazily translates text into the interface language through a
/// prioritised list of free providers, remembering every result on disk so
/// each string is only ever fetched once per language.
class Translator {
  Translator({
    required this.providers,
    this.cacheFile,
    this.maxChunk = 1500,
    this.target = _english,
  });

  /// Providers in the order they should be tried; re-read on every call so
  /// settings changes apply immediately.
  final List<TranslationBackend> Function() providers;
  File? cacheFile;
  final int maxChunk;

  /// Language to translate into, re-read on every call so switching the
  /// interface language applies immediately.
  final String Function() target;

  static String _english() => 'en';

  /// The interface language, as a code the providers understand.
  static String interfaceLanguage() => I18n.instance.lang.languageTag;

  final Map<String, String> _cache = {};
  final Map<String, Future<String?>> _inFlight = {};
  Future<void> _saving = Future.value();

  static final _letter = RegExp(r'\p{L}', unicode: true);
  static final _latin = RegExp(r'\p{Script=Latin}', unicode: true);
  static final _cyrillic = RegExp(r'\p{Script=Cyrillic}', unicode: true);
  static final _han = RegExp(r'\p{Script=Han}', unicode: true);

  static RegExp _scriptOf(String target) => switch (target.split('-').first) {
    'ru' => _cyrillic,
    'zh' => _han,
    _ => _latin,
  };

  /// True when a meaningful share of the letters aren't in [target]'s
  /// script: the cheap check that keeps text already in that language off
  /// the network.
  static bool needsTranslation(String text, [String target = 'en']) {
    final letters = _letter.allMatches(text).length;
    if (letters == 0) return false;
    final foreign = letters - _scriptOf(target).allMatches(text).length;
    return foreign / letters > 0.3;
  }

  /// Cache key. English keeps the bare text so caches written before other
  /// target languages existed stay valid.
  static String _key(String text, String target) =>
      target == 'en' ? text : '$target|$text';

  /// The one wired to app settings and the on-disk cache.
  static final Translator instance = Translator(
    providers: _fromSettings,
    target: interfaceLanguage,
  );

  static const providerIds = ['google', 'mymemory', 'libre'];

  static bool get enabled => Settings.instance.get('translate_enabled', true);

  static List<TranslationBackend> _fromSettings() {
    final libreUrl = Settings.instance.get('translate_libre_url', '').trim();
    final all = <String, TranslationBackend Function()>{
      'google': GoogleTranslateProvider.new,
      'mymemory': MyMemoryProvider.new,
      if (libreUrl.isNotEmpty) 'libre': () => LibreTranslateProvider(libreUrl),
    };
    final first = Settings.instance.get('translate_provider', 'google');
    final order = [
      if (all.containsKey(first)) first,
      ...all.keys.where((k) => k != first),
    ];
    return [for (final k in order) all[k]!()];
  }

  /// Points the singleton at its cache file and loads what's already there.
  Future<void> init() async {
    cacheFile ??= File(
      p.join((await AppPaths.workspace()).path, 'translations.json'),
    );
    await load();
  }

  Future<void> load() async {
    final f = cacheFile;
    if (f == null || !await f.exists()) return;
    try {
      final j = jsonDecode(await f.readAsString());
      if (j is Map) {
        j.forEach((k, v) {
          if (k is String && v is String) _cache[k] = v;
        });
      }
    } catch (e) {
      dlog('translation cache unreadable, starting fresh: $e');
    }
  }

  /// Waits for any pending cache write.
  Future<void> flush() => _saving;

  /// The translation if we already have it, without touching the network.
  String? cached(String text) {
    final to = target();
    return needsTranslation(text, to) ? _cache[_key(text, to)] : text;
  }

  /// [text] in the target language, or null when every provider failed.
  /// Text already in that language comes back untouched.
  Future<String?> translate(String text) {
    final to = target();
    if (!needsTranslation(text, to)) return Future.value(text);
    final key = _key(text, to);
    final hit = _cache[key];
    if (hit != null) return Future.value(hit);
    return _inFlight[key] ??= _fetch(text, to, key).whenComplete(() {
      // block body: an arrow would return the removed future, and
      // whenComplete would then wait on itself forever
      _inFlight.remove(key);
    });
  }

  Future<String?> _fetch(String text, String to, String key) async {
    for (final prov in providers()) {
      try {
        final out = await _viaProvider(prov, text, to);
        _cache[key] = out;
        _save();
        return out;
      } catch (e) {
        dlog('translate via ${prov.id} failed: $e');
      }
    }
    return null;
  }

  Future<String> _viaProvider(
    TranslationBackend prov,
    String text,
    String to,
  ) async {
    final pieces = chunkText(
      text,
      maxChunk < prov.maxChunk ? maxChunk : prov.maxChunk,
    );
    final out = StringBuffer();
    for (final piece in pieces) {
      final m = RegExp(r'^(\s*)([\s\S]*?)(\s*)$').firstMatch(piece)!;
      final core = m.group(2)!;
      out.write(m.group(1));
      // providers can drop surrounding whitespace, so re-wrap it ourselves
      out.write(core.isEmpty ? '' : await prov.translate(core, to));
      out.write(m.group(3));
    }
    return out.toString();
  }

  void _save() {
    final f = cacheFile;
    if (f == null) return;
    final snapshot = jsonEncode(_cache);
    _saving = _saving.then((_) async {
      try {
        await f.parent.create(recursive: true);
        await f.writeAsString(snapshot);
      } catch (e) {
        dlog('translation cache write failed: $e');
      }
    });
  }
}

/// Whether the detail page currently shows the original text instead of
/// the translation.
final ValueNotifier<bool> showOriginalText = ValueNotifier(false);
