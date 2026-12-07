import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/remote_files.dart';

void main() {
  test('remoteDeleteAllowed blocks root-level directories', () {
    expect(remoteDeleteAllowed(RemoteEntry('/', '/', true, 0, '')), isFalse);
    expect(
      remoteDeleteAllowed(RemoteEntry('sdcard', '/sdcard', true, 0, '')),
      isFalse,
    );
    expect(
      remoteDeleteAllowed(
        RemoteEntry('Download', '/sdcard/Download', true, 0, ''),
      ),
      isTrue,
    );
    expect(
      remoteDeleteAllowed(RemoteEntry('hosts', '/etc/hosts', false, 0, '')),
      isTrue,
    );
  });
}
