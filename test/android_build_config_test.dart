import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Guards for the Android companion build: test signing only, no broad cleartext in production,
/// no backup of app data, and an APK workflow that never publishes a release.
void main() {
  String read(String p) => File(p).readAsStringSync();

  test(
    'production network config refuses cleartext; only the DEMO config allows it',
    () {
      expect(
        read('android/app/src/main/res/xml/network_security_config.xml'),
        contains('cleartextTrafficPermitted="false"'),
      );
      expect(
        read('android/app/src/main/res/xml/network_security_config_demo.xml'),
        contains('cleartextTrafficPermitted="true"'),
      );
      final manifest = read('android/app/src/main/AndroidManifest.xml');
      expect(manifest, isNot(contains('usesCleartextTraffic')));
      expect(manifest, contains('android:allowBackup="false"'));
      expect(manifest, contains(r'@xml/${clixsellNetworkConfig}'));
      expect(
        read('android/app/src/debug/AndroidManifest.xml'),
        isNot(contains('usesCleartextTraffic')),
      );
    },
  );

  test(
    'Gradle: DEMO is opt-in, separately identified, and signing is the debug (test) key only',
    () {
      final gradle = read('android/app/build.gradle.kts');
      expect(gradle, contains('clixsellDemo'));
      expect(gradle, contains('".demo"'));
      expect(gradle, contains('ClixSell DEMO'));
      expect(gradle, contains('network_security_config_demo'));
      expect(gradle, contains('TEST SIGNING ONLY'));
      expect(gradle, isNot(contains('storePassword')));
      expect(gradle, isNot(contains('keyPassword')));
      expect(
        Directory('android').listSync(recursive: true).where((f) {
          final n = f.path.toLowerCase();
          return n.endsWith('.jks') ||
              n.endsWith('.keystore') ||
              n.endsWith('key.properties');
        }),
        isEmpty,
      );
    },
  );

  test(
    'APK workflow builds and uploads an artifact only (no release, read-only token, no main)',
    () {
      final wf = read('.github/workflows/android-apk.yml');
      expect(wf, contains('permissions:\n  contents: read'));
      expect(wf, contains('actions/upload-artifact@'));
      expect(wf, contains('--enforce-lockfile'));
      expect(wf, contains('flutter test'));
      expect(wf, isNot(contains('action-gh-release')));
      expect(wf, isNot(contains('gh release')));
      expect(wf, isNot(contains('contents: write')));
      final on = wf.substring(wf.indexOf('on:'), wf.indexOf('permissions:'));
      expect(on, contains('- feature/graduation-android-integration'));
      expect(on, isNot(contains('- main')));
    },
  );
}
