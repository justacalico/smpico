import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/downloads.dart';
import 'package:smpico/widgets/download_widgets.dart';

DownloadJob _job({int received = 0, int total = 0, int speed = 0}) {
  final j = DownloadJob(
    '1',
    'Game',
    'https://example.com/g.zip',
    'direct',
    Directory.systemTemp,
  );
  j.received = received;
  j.total = total;
  j.speed = speed;
  return j;
}

void main() {
  test('shows bytes only before the first speed sample', () {
    final s = transferSubtitle(_job(received: 1024, total: 4096));
    expect(s, isNot(contains('/s')));
    expect(s, isNot(contains('ETA')));
  });

  test('shows speed and ETA while transferring', () {
    final s = transferSubtitle(
      _job(received: 0, total: 10 * 1024 * 1024, speed: 1024 * 1024),
    );
    expect(s, contains('/s'));
    expect(s, contains('ETA 10s'));
  });

  test('unknown total: speed but no ETA', () {
    final s = transferSubtitle(_job(received: 1024, speed: 2048));
    expect(s, contains('?'));
    expect(s, contains('/s'));
    expect(s, isNot(contains('ETA')));
  });
}
