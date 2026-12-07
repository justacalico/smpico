import 'package:flutter/foundation.dart';

const _maxRecent = 1000;
final _recent = <String>[];

/// Log a line. The last [_maxRecent] lines are kept in memory in every build
/// (so a failed download can copy them); debug builds also print them.
void dlog(String msg) {
  final ts = DateTime.now().toIso8601String().substring(11, 23);
  _recent.add('$ts $msg');
  if (_recent.length > _maxRecent) {
    _recent.removeRange(0, _recent.length - _maxRecent);
  }
  if (kDebugMode) debugPrint('[smpico] $msg');
}

/// The most recent log lines, oldest first.
List<String> recentLog() => List.unmodifiable(_recent);
