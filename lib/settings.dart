import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'i18n.dart';

class Settings extends ChangeNotifier {
  Settings._();
  static final Settings instance = Settings._();

  late SharedPreferences _p;

  Future<void> init() async {
    _p = await SharedPreferences.getInstance();
    final l = get<String>('language', 'system');
    I18n.instance.applySaved(l);
  }

  T get<T>(String key, T fallback) {
    final v = _p.get(key);
    if (v is T) return v;
    return fallback;
  }

  Future<void> set(String key, Object? value) async {
    if (value == null) {
      await _p.remove(key);
    } else if (value is bool) {
      await _p.setBool(key, value);
    } else if (value is int) {
      await _p.setInt(key, value);
    } else if (value is double) {
      await _p.setDouble(key, value);
    } else if (value is String) {
      await _p.setString(key, value);
    } else if (value is List<String>) {
      await _p.setStringList(key, value);
    }
    notifyListeners();
  }

  bool contains(String key) => _p.containsKey(key);

  Future<void> remove(String key) async {
    await _p.remove(key);
    notifyListeners();
  }

  Future<void> resetAll() async {
    await _p.clear();
    notifyListeners();
  }

  /// Default value for `torbox_enabled` (off while TorBox is experimental).
  static const bool torboxEnabledDefault = false;

  /// Whether TorBox is enabled as a download source in preferences.
  bool get torboxEnabled => get<bool>('torbox_enabled', torboxEnabledDefault);
}
