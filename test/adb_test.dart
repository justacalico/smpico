import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/adb.dart';

void main() {
  test('shellQuote escapes values for a POSIX shell', () {
    expect(shellQuote('plain'), "'plain'");
    expect(shellQuote('two words'), "'two words'");
    expect(shellQuote("a'b"), "'a'\\''b'");
    expect(shellQuote(r'$HOME/`whoami`'), r"'$HOME/`whoami`'");
  });
}
