import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Auto-update installer integration: the updater service is installed by ClixSell_Setup.exe in both modes with
/// least privilege, never as LocalSystem; production stays off; the Windows end-to-end test runs only on a
/// disposable runner with a throw-away TEST key.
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
  final e2e = File(
    'tools/windows_autoupdate_e2e/Test-AutoUpdateE2E.ps1',
  ).readAsStringSync();
  final wf = File('.github/workflows/windows-installer.yml').readAsStringSync();

  test('updater service: virtual account, never LocalSystem, no password', () {
    expect(updaterXml, contains('<domain>NT SERVICE</domain>'));
    expect(updaterXml, contains('<user>ClixSellUpdater</user>'));
    expect(updaterXml.toLowerCase(), isNot(contains('localsystem</')));
    expect(updaterXml, isNot(contains('<password')));
    expect(helper, contains(r'$UpdaterAccount = "NT SERVICE\$UpdaterId"'));
    expect(
      helper,
      contains(r'if ($u.StartName -ne $UpdaterAccount) {'),
      reason: 'the registered account is verified',
    );
  });

  test(
    'least privilege grants: no keys folder, no full control, server service start/stop only',
    () {
      final install = helper.substring(
        helper.indexOf('function Install-Updater'),
        helper.indexOf('function Grant-UpdaterInstallState'),
      );
      expect(install, isNot(contains(r"'keys'")));
      expect(install, isNot(contains(r'keys\')));
      expect(install, isNot(contains(r'${who}:(OI)(CI)F')));
      expect(install, contains('(A;;RPWPLCLORC;;;'));
      expect(install, contains("'QueryValues,SetValue,ReadKey'"));
      expect(install, contains(r'"${who}:(AD)"'));
      // the store server service account has no access to the updater folder
      expect(
        install,
        contains(
          "'/inheritance:r', '/grant:r', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F', \"\${who}:(OI)(CI)M\"",
        ),
      );
      expect(
        helper,
        contains(
          "foreach (\$d in 'data', 'keys', 'backups', 'logs') { Set-RestrictedAcl",
        ),
      );
    },
  );

  test(
    'setup stops the updater first and starts it only after its own registry record',
    () {
      expect(iss, contains('function PrepareToInstall'));
      expect(iss, contains('Stop-Service -Name ClixSellUpdater'));
      final post = iss.substring(iss.indexOf('procedure CurStepChanged'));
      expect(
        post.indexOf("RegWriteDWordValue(HKLM, RegKey, 'Schema'"),
        lessThan(post.indexOf('-Action StartUpdater')),
      );
      expect(helper, contains('Stop-Updater                '));
      expect(
        helper.indexOf('Remove-Updater'),
        lessThan(
          helper.indexOf(
            r'$svc = Get-OurService',
            helper.indexOf("if (\$Action -eq 'Uninstall')"),
          ),
        ),
      );
      expect(iss, contains(r'Type: filesandordirs; Name: "{app}\versions"'));
      expect(iss, isNot(contains('{commonappdata}\\ClixSell"; Type')));
    },
  );

  test(
    'test update configuration: TEST keys only, validated by the helper; production needs none',
    () {
      expect(helper, contains("if (\"\$(\$cfg.environment)\" -ne 'test')"));
      expect(
        helper,
        contains(
          "foreach (\$k in @(\$trust.keys)) { if (\"\$(\$k.environment)\" -ne 'test')",
        ),
      );
      expect(iss, contains("CmdParam('UPDATECONFIG')"));
    },
  );

  test(
    'store server writes the update gate token into the protected data folder',
    () {
      expect(
        serverXml,
        contains(
          r'"--clixsell.update.gate-token-file={{DATA_DIR}}\data\update-gate.token"',
        ),
      );
    },
  );

  test(
    'end-to-end test: disposable runner only, throw-away TEST key deleted, all scenarios',
    () {
      expect(e2e, contains(r'if (-not $env:GITHUB_ACTIONS'));
      expect(e2e, contains('keygen --environment test'));
      expect(e2e, isNot(contains('--environment production')));
      expect(
        e2e,
        contains(r'Remove-Item -Recurse -Force -LiteralPath $KeyDir'),
      );
      for (final s in [
        'OPEN_SHIFTS',
        'RECENT_ACTIVITY',
        'UPDATE_IN_PROGRESS',
        "-match 'INSTALLED'",
        "-match 'ROLLED_BACK'",
        'start-up repair: ABORTED',
        "-match 'FAILED_NEEDS_ATTENTION'",
        'must run build',
        'automatic updates are DISABLED',
        'encryption keys unchanged',
        'store data kept byte-identical by uninstall',
      ]) {
        expect(e2e, contains(s), reason: s);
      }
      final job = wf.substring(wf.indexOf('  autoupdate-e2e:'));
      expect(job, contains('needs: windows-installer'));
      expect(job, contains('runs-on: windows-2022'));
      expect(job, contains('mode: [Server, Cashier]'));
      expect(job, contains('Test-AutoUpdateE2E.ps1'));
    },
  );

  test(
    'unattended setup never waits for a click and reports a failed configuration as an exit code',
    () {
      expect(
        RegExp(r'(?<![A-Za-z])MsgBox\(').hasMatch(iss),
        isFalse,
        reason: 'MsgBox ignores /SUPPRESSMSGBOXES: use SuppressibleMsgBox',
      );
      expect(iss, contains('function GetCustomSetupExitCode: Integer;'));
      expect(iss, contains('if InstallFailed then Result := 8'));
      expect(e2e, contains('function Wait-Setup'));
      expect(
        e2e,
        isNot(
          contains(
            r'$Installer -ArgumentList (@('
            "'/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', \"/LOG=`\"\$log`\"\") + \$SetupArgs) -Wait",
          ),
        ),
      );
    },
  );

  test(
    'silent store server setup: password from the file only; helper errors are logged; scripts parse in PowerShell 5.1',
    () {
      expect(
        iss,
        contains('(CurPageID = PasswordPage.ID) and not WizardSilent()'),
      );
      expect(iss, contains('if not UnattendedPassword(P) then'));
      expect(helper, contains('FAILED (unexpected error)'));
      expect(e2e, contains('parses in Windows PowerShell 5.1'));
    },
  );

  test(
    'helper does not depend on module auto-loading for hashes and resets an inherited module path',
    () {
      expect(helper, isNot(contains('Get-FileHash')));
      expect(helper, contains('function Get-Sha256'));
      expect(
        helper,
        contains(
          r"$machineModules = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')",
        ),
      );
    },
  );

  test(
    'registry rights are set with the .NET API (Get-Acl -LiteralPath fails on HKLM in 5.1)',
    () {
      expect(helper, isNot(contains('Get-Acl -LiteralPath')));
      expect(
        helper,
        contains(
          r"[Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('SOFTWARE\ClixSell'",
        ),
      );
      expect(e2e, isNot(contains(r"Get-Acl -LiteralPath 'HKLM:")));
    },
  );

  test(
    'updater writes its registry record with only the rights setup granted (no reg.exe, no CreateSubKey)',
    () {
      final reg = File(
        'updater/src/main/java/com/clixsell/updater/InstallRegistry.java',
      ).readAsStringSync();
      expect(reg, isNot(contains('"reg.exe"')));
      expect(reg, contains("RegistryRights]'SetValue, QueryValues'"));
      expect(reg, isNot(contains('Bypass')));
      expect(e2e, contains("'LC,LO,RC,RP,WP'"));
      expect(e2e, contains('receipt link created for sale'));
      expect(e2e, contains('[IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete'));
    },
  );
}
