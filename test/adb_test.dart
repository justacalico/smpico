import 'package:flutter_test/flutter_test.dart';
import 'package:smpico/core/adb.dart';
import 'package:smpico/core/installer.dart';

void main() {
  test('shellQuote escapes values for a POSIX shell', () {
    expect(shellQuote('plain'), "'plain'");
    expect(shellQuote('two words'), "'two words'");
    expect(shellQuote("a'b"), "'a'\\''b'");
    expect(shellQuote(r'$HOME/`whoami`'), r"'$HOME/`whoami`'");
  });

  test('detects the Android 10 Matrix fresh-install crash risk', () {
    expect(
      DeviceInfo(
        matrixVersion: '9.9.9',
        androidRelease: '10',
      ).matrixAndroid10InstallBug,
      isTrue,
    );
    expect(
      DeviceInfo(
        matrixVersion: '9.9.9',
        androidRelease: '12',
      ).matrixAndroid10InstallBug,
      isFalse,
    );
    expect(
      DeviceInfo(
        matrixVersion: '5.3.0',
        androidRelease: '10',
      ).matrixAndroid10InstallBug,
      isFalse,
    );
  });

  test('detects package manager crash output', () {
    expect(
      isPackageManagerCrash(
        'cmd: Failure calling service package: Broken pipe (32)',
      ),
      isTrue,
    );
    expect(isPackageManagerCrash("cmd: Can't find service: package"), isTrue);
    expect(isPackageManagerCrash('Failure [INSTALL_FAILED_ABORTED]'), isFalse);
  });
}
