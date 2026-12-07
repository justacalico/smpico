import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/downloads.dart';
import 'package:smpico/core/log.dart';

void main() {
  test('diagnostics has the job details, its error and the recent log', () {
    dlog('download start: Diag Game -> /tmp/diag.zip');
    dlog('device details refreshed: PICO 4 (1.2.3.4:5555)');
    dlog('download FAILED: Diag Game: HttpException: Connection closed');

    final j = DownloadJob(
      '1',
      'Diag Game',
      'https://example.com/diag.zip',
      'direct',
      Directory.systemTemp,
    )
      ..state = DownloadState.failed
      ..fileName = 'diag.zip'
      ..received = 100
      ..total = 400
      ..fallbackReason = 'failed (Processing)'
      ..error = 'HttpException: Connection closed';

    final r = j.diagnostics();
    expect(r, contains('title:    Diag Game'));
    expect(r, contains('received: 100 / 400 bytes'));
    expect(r, contains('fallback: failed (Processing)'));
    expect(r, contains('error:    HttpException: Connection closed'));
    expect(r, contains('download start: Diag Game'));
    expect(r, contains('download FAILED: Diag Game'));
    // device polling noise is left out
    expect(r, isNot(contains('device details refreshed')));
  });

  test('recent log keeps only the newest 1000 lines', () {
    for (var i = 0; i < 1100; i++) {
      dlog('line $i');
    }
    final lines = recentLog();
    expect(lines, hasLength(1000));
    expect(lines.last, endsWith('line 1099'));
  });
}
