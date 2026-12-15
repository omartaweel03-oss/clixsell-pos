import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Graduation stabilization (review H-01, H-02, H-05, M-01..M-06): the safety rules of setup, the service
/// definitions and the Windows end-to-end test stay in place.
void main() {
  final helper = File(
    'tools/windows_installer/ClixSellSetupHelper.ps1',
  ).readAsStringSync();
  final iss = File('tools/windows_installer/ClixSell.iss').readAsStringSync();
  final updaterXml = File(
    'tools/windows_service/ClixSellUpdater.xml.template',
  ).readAsStringSync();
  final serverXml = File(
    'tools/windows_service/ClixSellServer.xml.template',
  ).readAsStringSync();
  final common = File(
    'tools/windows_service/ClixSellService.Common.ps1',
  ).readAsStringSync();
  final e2e = File(
    'tools/windows_autoupdate_e2e/Test-AutoUpdateE2E.ps1',
  ).readAsStringSync();
  final wf = File('.github/workflows/windows-installer.yml').readAsStringSync();
  final app = File(
    'backend/src/main/java/com/clixsell/pos/ClixsellBackendApplication.java',
  ).readAsStringSync();

  test(
    'H-01: the updater service runs from a fixed version folder, never through "current"',
    () {
      expect(
        updaterXml,
        contains(
          r'<executable>{{APP_DIR}}\versions\{{VERSION_DIR}}\runtime\bin\java.exe</executable>',
        ),
      );
      expect(
        updaterXml,
        contains(
          r'"{{APP_DIR}}\versions\{{VERSION_DIR}}\updater\clixsell-updater.jar"',
        ),
      );
      expect(updaterXml, isNot(contains(r'\current\')));
      expect(
        common,
        contains("VersionDir '\$VersionDir' is not a version folder name"),
      );
      expect(
        helper,
        contains(r'New-ClixSellUpdaterXml $AppDir $DataDir $VersionDir'),
      );
      // its own definition file only; no right to create files in the service folder
      expect(
        helper,
        contains(
          r'''Invoke-Icacls (Join-Path $svcDir "$UpdaterId.xml") @('/grant', "${who}:M")''',
        ),
      );
      expect(
        helper,
        isNot(contains(r'''Invoke-Icacls $svcDir @('/grant', "${who}''')),
      );
      // a new link first, then the old one removed and the new one renamed
      final link = helper.substring(helper.indexOf('function Set-CurrentLink'));
      expect(
        link.indexOf('mklink /J "\$n"'),
        lessThan(link.indexOf('rmdir "\$c"')),
      );
    },
  );

  test(
    'H-02: a held store server refuses to start; the hold is passed to it by its service definition',
    () {
      expect(
        serverXml,
        contains(
          r'"--clixsell.update.install-state-file={{DATA_DIR}}\config\install-state.json"',
        ),
      );
      expect(
        common,
        contains(
          r'--clixsell.update.install-state-file=$DataDir\config\install-state.json',
        ),
      );
      expect(
        app.indexOf('UpdateHold.check(args)'),
        lessThan(app.indexOf('SpringApplication.run')),
        reason: 'checked before Spring opens the database',
      );
      expect(helper, contains('Clear-ServerHold'));
      expect(helper, contains('Set-ServerHold'));
    },
  );

  test(
    'M-01/M-03: setup prepares BEFORE copying files: lock, interrupted update, update gate',
    () {
      final prep = iss.substring(iss.indexOf('function PrepareToInstall'));
      expect(prep, contains("ExtractTemporaryFile('ClixSellSetupHelper.ps1')"));
      expect(prep, contains('-Action Prepare'));
      expect(helper, contains("ValidateSet('Prepare', 'InstallServer'"));
      expect(
        helper,
        contains('{"action":"close","leaseSeconds":1800,"quietSeconds":60}'),
      );
      expect(helper, contains('close all open cash shifts first'));
      expect(helper, contains('[IO.FileShare]::None'));
      expect(
        helper,
        contains('recover --app-dir \$AppDir --data-dir \$DataDir'),
      );
      // a running server is never stopped without the gate, also inside the install action
      final server = helper.substring(helper.indexOf('# ── Store server'));
      expect(
        server.indexOf('Close-GateForSetup'),
        lessThan(
          server.indexOf(
            "Stop-Service -Name \$ServiceId; Write-Log 'service stopped (graceful)'",
          ),
        ),
      );
    },
  );

  test(
    'M-02: version folders are immutable and verified; M-04: the pre-install backup is checked by SQLite',
    () {
      final files = iss.substring(
        iss.indexOf('[Files]'),
        iss.indexOf('[Icons]'),
      );
      expect(
        files,
        isNot(
          contains(
            r'DestDir: "{app}\versions\{#VerDir}\app"; Flags: recursesubdirs createallsubdirs ignoreversion',
          ),
        ),
      );
      for (final line
          in files.split('\n').where((l) => l.contains(r'{app}\versions\'))) {
        expect(line, contains('onlyifdoesntexist'), reason: line);
        expect(line, isNot(contains('ignoreversion')), reason: line);
      }
      expect(helper, contains('Test-VersionFolder \$VersionDir \$true'));
      expect(helper, contains('db-check --database \$Copy'));
      expect(helper, contains('was not closed cleanly'));
    },
  );

  test(
    'M-02: setup verifies exactly the release files it installs in the version folder',
    () {
      final m = RegExp(
        r"\$InstalledReleaseFiles = '([^']+)'",
      ).firstMatch(helper);
      expect(m, isNotNull);
      final installed = RegExp(m!.group(1)!);
      final files = iss.substring(
        iss.indexOf('[Files]'),
        iss.indexOf('[Icons]'),
      );
      final sources = RegExp(
        r'Source: "\{#ReleaseDir\}\\([^"*]+?)(\\\*)?"; DestDir: "\{app\}\\versions\\',
      ).allMatches(files).toList();
      expect(sources.length, greaterThanOrEqualTo(8));
      for (final s in sources) {
        final rel = s.group(1)!.replaceAll(r'\', '/');
        final sample = s.group(2) != null ? '$rel/sub/file.bin' : rel;
        expect(
          installed.hasMatch(sample),
          isTrue,
          reason: '$sample is installed, so it must be verified',
        );
      }
      // release files setup does not install are not demanded from the installed folder
      for (final notInstalled in [
        'BUILD-VERIFICATION.txt',
        'config/README.txt',
        'config/clixsell-client.cashier.json',
      ]) {
        expect(installed.hasMatch(notInstalled), isFalse, reason: notInstalled);
      }
    },
  );

  test(
    'H-05: failures after the server was stopped are recovered; cancelled setup restarts the services',
    () {
      expect(helper, contains('function Invoke-FailureRecovery'));
      expect(
        helper,
        contains(
          r'function Fail([string]$Text) { Write-Log "FAILED: $Text"; Invoke-FailureRecovery; exit 2 }',
        ),
      );
      expect(helper, contains('recovery: previous store server started'));
      expect(iss, contains('procedure DeinitializeSetup();'));
      expect(iss, contains('if PreparedStop and not ConfigureRan then'));
    },
  );

  test(
    'Windows E2E covers every fix; CI runs on this branch (main is still not a trigger)',
    () {
      for (final s in [
        'manual setup with an OPEN cash shift is refused',
        'setup recovered the previous installation itself (H-05)',
        'the interrupted automatic update was repaired by setup first',
        'no program file of the installed version was replaced (M-02)',
        'pre-install backup checked by SQLite: OK integrity ok',
        'updater service definition repointed to',
        'start-up repair: REPAIRED',
        'a held store server refuses to start',
        'resolve --action restore-backup --confirm RESTORE',
        'update backup checked by SQLite integrity_check (M-04)',
      ]) {
        expect(e2e, contains(s), reason: s);
      }
      final on = wf.substring(wf.indexOf('on:'), wf.indexOf('permissions:'));
      expect(on, contains('- feature/graduation-stability-fixes'));
      expect(on, contains('- feature/graduation-desktop-final'));
      expect(on, contains('- feature/graduation-windows-real-fixes'));
      expect(on, contains('- feature/graduation-android-integration'));
      expect(on, isNot(contains('- main')));
    },
  );
  test('E2E: a script-wide variable is never assigned again under another letter case '
      '(PowerShell names are case-insensitive)', () {
    final topLevel = RegExp(
      r'^\$([A-Za-z][A-Za-z0-9]*)\s*=',
      multiLine: true,
    ).allMatches(e2e).map((m) => m.group(1)!).toSet();
    final assigned = RegExp(
      r'^\s+\$([A-Za-z][A-Za-z0-9]*)\s*=',
      multiLine: true,
    ).allMatches(e2e).map((m) => m.group(1)!);
    for (final name in assigned) {
      for (final top in topLevel) {
        if (name != top && name.toLowerCase() == top.toLowerCase()) {
          fail('\$$name overwrites the script variable \$$top');
        }
      }
    }
    // the updater jar used to publish TEST manifests keeps its meaning for the whole run
    expect(
      e2e,
      contains(r"$Jar = Join-Path $Base 'updater\clixsell-updater.jar'"),
    );
    expect(e2e, contains(r'$serverJar = Join-Path $AppDir'));
    // step 4: the updater service is stopped before B is published again, so its own background check cannot
    // install B before the test's check does
    final step4 = e2e.indexOf('# 4. success A -> B');
    final stop = e2e.indexOf('Stop-Service ClixSellUpdater', step4);
    final publish = e2e.indexOf(r'Publish $B 1', step4);
    expect(step4, greaterThan(0));
    expect(stop, greaterThan(step4));
    expect(stop, lessThan(publish));
  });
}
