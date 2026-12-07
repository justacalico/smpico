import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/devices.dart';

void main() {
  test('parseInetAddress reads wlan0 output without shell-side grep', () {
    const out = '''
3: wlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc mq state UP group default qlen 3000
    inet 192.168.1.42/24 brd 192.168.1.255 scope global wlan0
       valid_lft forever preferred_lft forever
''';
    expect(parseInetAddress(out), '192.168.1.42');
    expect(parseInetAddress(''), isNull);
    expect(parseInetAddress('    inet6 fe80::1/64 scope link'), isNull);
  });
}
