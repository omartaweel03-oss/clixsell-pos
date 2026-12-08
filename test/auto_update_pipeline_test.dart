import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Auto-update guards: CI may only build, test and produce an UNSIGNED release candidate. It never holds a
/// production signing key, never signs for production, never publishes, and the updater trusts no test key.
void main() {
  final wf = File('.github/workflows/windows-installer.yml').readAsStringSync();
  final code = wf
      .split('\n')
      .where((l) => !l.trimLeft().startsWith('#'))
      .map((l) => l.replaceAll(RegExp(r'\s+#\s.*$'), ''))
      .join('\n');

  test(
    'CI creates only a throw-away TEST key, deletes it, and proves production rejects it',
    () {
      expect(code, contains('keygen --environment test'));
      expect(code, isNot(contains('keygen --environment production')));
      expect(
        code,
        isNot(contains('--environment production --channel stable')),
      );
      expect(code, contains(r'Remove-Item -Recurse -Force -LiteralPath $tmp'));
      expect(
        code,
        contains(
          r"if (Test-Path -LiteralPath $key) { throw 'the throw-away key was not deleted' }",
        ),
      );
      expect(
        code,
        contains(
          r'if ($LASTEXITCODE -ne 3) { throw "a TEST signature must be rejected by a production installation',
        ),
      );
      expect(code, contains('verify-package'));
    },
  );

  test(
    'the release candidate is uploaded UNSIGNED as a workflow artifact only',
    () {
      final rc = code.substring(
        code.indexOf('Upload the UNSIGNED release candidate'),
      );
      expect(rc, contains(r'*.zip'));
      expect(rc, contains(r'*.zip.sha256'));
      for (final forbidden in [
        '.sig',
        'manifest',
        '.key',
        'trust',
        'throwaway',
      ]) {
        expect(rc, isNot(contains(forbidden)), reason: forbidden);
      }
      expect(code, contains('feature/auto-update'));
    },
  );

  test(
    'both Linux and Windows run the updater tests; on Windows none may be skipped',
    () {
      expect(code, contains('mvn -B -ntp -f updater/pom.xml test'));
      expect(code, contains(r'mvn -B -ntp -f updater\pom.xml package'));
      expect(
        code,
        contains(
          "if (\$skip -ne 0) { throw 'on Windows no updater test may be skipped",
        ),
      );
    },
  );

  test(
    'the updater ships no test key and no private key; production trusts nothing yet (fail closed)',
    () {
      final trust =
          jsonDecode(
                File(
                  'updater/src/main/resources/trusted-keys.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      final keys = trust['keys'] as List<dynamic>;
      for (final k in keys) {
        expect((k as Map<String, dynamic>)['environment'], 'production');
      }
      for (final f in Directory(
        'updater',
      ).listSync(recursive: true).whereType<File>()) {
        if (f.path.contains(
          '${Platform.pathSeparator}target${Platform.pathSeparator}',
        )) {
          continue;
        }
        expect(
          f.path.endsWith('.key') ||
              f.path.endsWith('.pem') ||
              f.path.endsWith('.p12'),
          isFalse,
          reason: f.path,
        );
        final text = f.readAsStringSync();
        expect(text, isNot(contains('PRIVATE KEY-----')), reason: f.path);
      }
    },
  );

  test(
    'the update-readiness endpoint answers only the local computer and fails closed on open shifts',
    () {
      final c = File(
        'backend/src/main/java/com/clixsell/pos/system/UpdateReadinessController.java',
      ).readAsStringSync();
      expect(c, contains('isLoopbackAddress'));
      expect(c, contains("status = 'OPEN'"));
      final sec = File(
        'backend/src/main/java/com/clixsell/pos/config/SecurityConfig.java',
      ).readAsStringSync();
      expect(
        sec,
        contains(
          '.requestMatchers(HttpMethod.GET, "/api/system/update-readiness").permitAll()',
        ),
      );
      expect(sec, isNot(contains('"/api/system/**").permitAll()')));
    },
  );
}
