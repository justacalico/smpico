import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/adb.dart';
import 'package:smpico/pages/device_page.dart';

void main() {
  test('headset images match neo 2 models', () {
    expect(
      headsetImageAsset(DeviceInfo(model: 'PICO Neo 2')),
      'assets/icons/neo2.png',
    );
    expect(
      headsetImageAsset(DeviceInfo(model: 'PICO Neo 2 Eye')),
      'assets/icons/neo2eye.png',
    );
    expect(
      headsetImageAsset(DeviceInfo(model: 'PICO Neo 2 Pro')),
      'assets/icons/neo2eye.png',
    );
  });

  test('headset images match neo 3 models', () {
    for (final model in [
      'PICO Neo 3 Pro',
      'PICO Neo 3 Link',
      'PICO Neo 3 Pro Eye',
    ]) {
      expect(
        headsetImageAsset(DeviceInfo(model: model)),
        'assets/icons/neo3.png',
      );
    }
  });

  test('headset images match hardware model codes', () {
    expect(
      headsetImageAsset(DeviceInfo(model: 'A7H10')),
      'assets/icons/neo3.png',
    );
    expect(
      headsetImageAsset(DeviceInfo(model: 'A7B10')),
      'assets/icons/neo2eye.png',
    );
  });

  test('headset images keep pico 4 models matched', () {
    expect(
      headsetImageAsset(DeviceInfo(model: 'PICO 4 Ultra')),
      'assets/icons/p4u.png',
    );
    expect(
      headsetImageAsset(DeviceInfo(model: 'PICO 4 Enterprise')),
      'assets/icons/p4e.png',
    );
    expect(
      headsetImageAsset(DeviceInfo(model: 'PICO 4')),
      'assets/icons/p4.png',
    );
  });
}
