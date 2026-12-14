import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// P-A2.3: the GitHub Actions installer workflow may only BUILD a test installer as an artifact.
/// It must never publish a release, deploy, use secrets, write to the repository or run on main pushes.
void main() {
  final wf = File('.github/workflows/windows-installer.yml').readAsStringSync();
  // the workflow without comments (full-line and trailing "  # ..."): comments may name forbidden things
  final code = wf
      .split('\n')
      .where((l) => !l.trimLeft().startsWith('#'))
      .map((l) => l.replaceAll(RegExp(r'\s+#\s.*$'), ''))
      .join('\n');

  test(
    'read-only token, no secrets, no release, no deployment, no repository writes',
    () {
      expect(wf, contains('permissions:\n  contents: read'));
      for (final forbidden in [
        'secrets.',
        'contents: write',
        'releases',
        'gh release',
        'softprops/action-gh-release',
        'create-release',
        'environment:',
        'deployments',
        'git push',
        'packages: write',
        'id-token: write',
      ]) {
        expect(code, isNot(contains(forbidden)), reason: forbidden);
      }
    },
  );

  test(
    'runs only on the feature branch (and by hand), never on pushes to main',
    () {
      final on = code.substring(
        code.indexOf('\non:'),
        code.indexOf('\npermissions:'),
      );
      expect(on, contains('branches:\n      - feature/windows-installer-pa23'));
      expect(on, contains('workflow_dispatch'));
      expect(on, isNot(contains('main')));
      expect(on, isNot(contains('pull_request_target')));
      expect(on, isNot(contains('tags:')));
    },
  );

  test('every external action is pinned to a full commit SHA', () {
    final uses = RegExp(
      r'uses:\s*(\S+)',
    ).allMatches(code).map((m) => m.group(1)!).toList();
    expect(uses, isNotEmpty);
    for (final u in uses) {
      expect(
        RegExp(r'^[\w.-]+/[\w.-]+@[0-9a-f]{40}$').hasMatch(u),
        isTrue,
        reason: '$u is not pinned to a commit',
      );
    }
  });

  test(
    'controlled tool versions: Flutter tag verified against its commit, Java 21 Temurin JDK, Inno Setup 6.3+',
    () {
      expect(code, contains("FLUTTER_TAG: '3.47.9'"));
      expect(
        code,
        contains("FLUTTER_COMMIT: 'c197ca5199e9ee5661e865596c9c07294dfab51c'"),
      );
      final metadata = File('.metadata').readAsStringSync();
      expect(
        metadata,
        contains('revision: "c197ca5199e9ee5661e865596c9c07294dfab51c"'),
        reason: 'same Flutter as the project',
      );
      expect(code, contains('distribution: temurin'));
      expect(code, contains("java-version: '21'"));
      expect(code, contains("MIN_INNO_SETUP: '6.3'"));
      final wrapper = File(
        'backend/.mvn/wrapper/maven-wrapper.properties',
      ).readAsStringSync();
      expect(wrapper, contains('apache-maven-3.9.16-bin.zip'));
      expect(wrapper, matches(RegExp(r'distributionSha256Sum=[0-9a-f]{64}')));
    },
  );

  test(
    'builds with the existing scripts from this commit, verifies, tests on Windows, uploads only the test artifact',
    () {
      for (final step in [
        r'Build-ClixSellRelease.ps1 -Revision $env:GITHUB_SHA',
        r'Verify-ClixSellRelease.ps1 -Path $rel[0].FullName -ExpectedCommit',
        'Test-S1ScriptHelpers.ps1',
        'New-ClixSellServiceConfig.ps1',
        r'Build-ClixSellInstaller.ps1 -ReleasePath $env:RELEASE_DIR',
        "-notlike '*TEST BUILD*'",
        'needs: checks',
        'flutter test',
        'if-no-files-found: error',
      ]) {
        expect(code, contains(step), reason: step);
      }
      final uploadStart = code.indexOf('Upload the TEST BUILD installer');
      // up to the end of this job: later jobs (e.g. the clean C++ runtime test) are checked on their own
      final nextJob = RegExp(
        r'\n  [a-z][a-z0-9-]*:\n',
      ).firstMatch(code.substring(uploadStart));
      final upload = code.substring(
        uploadStart,
        nextJob == null ? code.length : uploadStart + nextJob.start,
      );
      for (final f in [
        'ClixSell_Setup.exe',
        'ClixSell_Setup.exe.sha256',
        'INSTALLER-BUILD.txt',
      ]) {
        expect(upload, contains('\\$f'));
      }
      expect(upload, isNot(contains('runtime')));
      expect(upload, isNot(contains('.db')));
    },
  );

  test(
    'every build is scanned by Microsoft Defender with current signatures; detection or no scan fails the build',
    () {
      final scan = code.substring(
        code.indexOf('Security scan (Microsoft Defender'),
        code.indexOf('Upload the TEST BUILD installer'),
      );
      expect(scan, contains('-SignatureUpdate'));
      expect(scan, contains('-Scan -ScanType 3 -File'));
      expect(scan, contains("throw \"Defender scan of \$t returned \$code\""));
      expect(
        scan,
        contains(
          "throw 'Microsoft Defender (MpCmdRun.exe) is not available: no scan, no artifact'",
        ),
      );
      expect(scan, contains('Get-AuthenticodeSignature'));
      expect(
        code.substring(code.indexOf('Upload the TEST BUILD installer')),
        contains(r'\SECURITY-SCAN.txt'),
      );
    },
  );

  test(
    'the installer carries complete publisher metadata (still unsigned until a certificate is approved)',
    () {
      final iss = File(
        'tools/windows_installer/ClixSell.iss',
      ).readAsStringSync();
      for (final line in [
        'AppPublisherURL=',
        'VersionInfoCopyright=',
        'VersionInfoCompany=',
        'VersionInfoOriginalFileName=ClixSell_Setup.exe',
      ]) {
        expect(iss, contains(line));
      }
      expect(
        iss,
        isNot(contains('SignTool=')),
        reason: 'no signing configuration without an approved certificate',
      );
    },
  );
}
