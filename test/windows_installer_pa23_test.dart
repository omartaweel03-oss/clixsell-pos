import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// P-A2.3: safety rules of the Windows installer (tools/windows_installer). The installer itself can only be
/// compiled and run on Windows; these checks hold its source to the data-protection rules on every test run.
void main() {
  const dir = 'tools/windows_installer';
  final iss = File('$dir/ClixSell.iss').readAsStringSync();
  final helper = File('$dir/ClixSellSetupHelper.ps1').readAsStringSync();
  final build = File('$dir/Build-ClixSellInstaller.ps1').readAsStringSync();

  /// PowerShell code without <# #> blocks and # comments (comments may name forbidden things on purpose).
  final helperCode = helper
      .replaceAll(RegExp(r'<#[\s\S]*?#>'), '')
      .split('\n')
      .map(
        (l) => l.trimLeft().startsWith('#')
            ? ''
            : l.replaceAll(RegExp(r'\s#\s[^\n]*$'), ''),
      )
      .join('\n');

  String section(String name) {
    final start = iss.indexOf('[$name]');
    expect(start, greaterThanOrEqualTo(0), reason: '[$name] missing');
    final next = RegExp(
      r'^\[\w+\]',
      multiLine: true,
    ).allMatches(iss).map((m) => m.start).where((s) => s > start);
    return iss
        .substring(start, next.isEmpty ? iss.length : next.first)
        .split('\n')
        .where((l) => !l.trimLeft().startsWith(';'))
        .join('\n');
  }

  /// Pascal code without comments and string literals (so words inside messages do not count).
  /// Comments are removed first (one contains an apostrophe). The script has no // comments and "http://"
  /// appears inside a message, so // is deliberately not treated as a comment.
  String pascalCode() => section('Code')
      .replaceAll(RegExp(r'\{[^}]*\}'), '')
      .replaceAll(RegExp(r"'(?:[^']|'')*'"), "''");

  test(
    'identity, admin rights, 64-bit Windows 10 1809+, output name ClixSell_Setup, fixed program folder',
    () {
      final setup = section('Setup');
      expect(setup, contains('AppId={{8E3B6C2A-5F41-4C7B-9D2E-7A1C0B4F9E61}'));
      for (final line in [
        'PrivilegesRequired=admin',
        'ArchitecturesAllowed=x64compatible',
        'ArchitecturesInstallIn64BitMode=x64compatible',
        'MinVersion=10.0.17763',
        'OutputBaseFilename=ClixSell_Setup',
        r'DefaultDirName={autopf}\ClixSell',
        'DisableDirPage=yes',
      ]) {
        expect(setup, contains(line));
      }
    },
  );

  test('clearly a TEST BUILD everywhere the user sees it', () {
    expect(
      iss,
      contains(
        'AppVerName=ClixSell POS {#AppVersion} (TEST BUILD {#ShortCommit})',
      ),
    );
    expect(
      iss,
      contains(
        'VersionInfoDescription=ClixSell POS Setup - TEST BUILD (not for production use)',
      ),
    );
    expect(iss, contains('UninstallDisplayName=ClixSell POS (TEST BUILD)'));
    expect(section('Messages'), contains('THIS IS A TEST BUILD'));
    expect(build, contains('TEST BUILD'));
  });

  test('desktop and Start menu shortcuts through the "current" version link', () {
    expect(section('Tasks'), contains('Name: "desktopicon"'));
    final icons = section('Icons');
    expect(
      icons,
      contains(
        r'Name: "{autodesktop}\ClixSell POS"; Filename: "{app}\current\app\ClixSellPOS.exe"',
      ),
    );
    expect(
      icons,
      contains(
        r'Name: "{autoprograms}\ClixSell POS"; Filename: "{app}\current\app\ClixSellPOS.exe"',
      ),
    );
  });

  test(
    'versioned program folders; server, runtime and service files only in Store server mode',
    () {
      final files = section('Files');
      expect(files, contains(r'DestDir: "{app}\versions\{#VerDir}\app"'));
      for (final part in ['server', 'runtime', 'service']) {
        final line = files
            .split('\n')
            .firstWhere((l) => l.contains(r'{#ReleaseDir}\' + part + r'\*'));
        expect(line, contains('Check: IsServerMode'), reason: part);
      }
      final appLine = files
          .split('\n')
          .firstWhere((l) => l.contains(r'{#ReleaseDir}\app\*'));
      expect(appLine, isNot(contains('Check:')));
    },
  );

  test(
    'store data is never installed over, deleted or cleaned up by setup or uninstall',
    () {
      expect(section('Files'), isNot(contains('{commonappdata}')));
      final uninstallDelete = section('UninstallDelete');
      expect(uninstallDelete, isNot(contains('{commonappdata}')));
      for (final line
          in uninstallDelete.split('\n').where((l) => l.startsWith('Type:'))) {
        expect(line, contains('Name: "{app}'), reason: line);
      }
      expect(iss, isNot(contains('[Dirs]')));
      expect(iss, isNot(contains('uninsdeletevalue')));
      // the helper never deletes the database, keys, backups or settings; it only removes the password hand-off
      // file and the filled-in service files in the PROGRAM folder
      for (final m in RegExp(r'Remove-Item[^\n]*').allMatches(helperCode)) {
        final call = m.group(0)!;
        expect(
          call.contains(r'$PasswordFile') ||
              call.contains(r'Remove-Item -LiteralPath $p -Force'),
          isTrue,
          reason: call,
        );
      }
      expect(
        helper,
        contains(
          r'foreach ($f in "service\$ServiceId.xml", "service\$ServiceId.exe")',
        ),
      );
      expect(
        helper,
        contains('cmd.exe /d /c rmdir'),
        reason: 'the version link is removed as a link only',
      );
    },
  );

  test(
    'existing settings and keys are never overwritten; every existing database is backed up first',
    () {
      expect(
        helper,
        contains(
          r'if (Test-Path -LiteralPath $file) { Write-Log "kept existing $file (not overwritten)"; return }',
        ),
      );
      expect(helper, isNot(contains(r'keys\receipt-link.key" -Force')));
      final backup = helper.indexOf(
        'pre-install backup of the existing database',
      );
      final start = helper.indexOf(
        'Start-Service -Name \$ServiceId\nif (-not (Wait-Health',
      );
      expect(backup, greaterThan(0));
      expect(
        start,
        greaterThan(backup),
        reason: 'backup before the (possibly migrating) server starts',
      );
      expect(
        helper,
        contains(
          r"if ((Get-FileHash -LiteralPath $copy).Hash -ne (Get-FileHash -LiteralPath $db).Hash)",
        ),
      );
    },
  );

  test('no downgrade: setup and helper refuse an older build or schema', () {
    expect(
      iss,
      contains(
        "RegQueryDWordValue(HKLM, RegKey, 'Build', OldBuild) and (OldBuild > {#AppBuild})",
      ),
    );
    expect(
      iss,
      contains(
        "RegQueryDWordValue(HKLM, RegKey, 'Schema', OldSchema) and (OldSchema > {#SchemaNumber})",
      ),
    );
    expect(helper, contains('no downgrade'));
    expect(
      helper,
      contains(
        'Nothing was rolled back automatically (a newer schema may already be in the database)',
      ),
    );
  });

  test(
    'no second store server: a foreign ClixSellServer service stops setup; cashier mode refuses a server PC',
    () {
      expect(
        iss,
        contains(
          r"ServiceKey = 'SYSTEM\CurrentControlSet\Services\ClixSellServer'",
        ),
      );
      expect(
        iss,
        contains('Setup stops so that no second store server is installed.'),
      );
      expect(helper, contains('not ours, not touched'));
      expect(
        helper,
        contains('this computer runs the \$ServiceId service (store server)'),
      );
      final cashier = helper.substring(
        helper.indexOf("if (\$Action -eq 'InstallCashier')"),
        helper.indexOf('# ── Store server'),
      );
      expect(
        RegExp(r'\.exe"?\)?\s+install\b').hasMatch(cashier),
        isFalse,
        reason: 'no service registration in cashier mode',
      );
      expect(cashier, isNot(contains('clixsell.db')));
      expect(cashier, contains("mode = 'cashier'"));
    },
  );

  test(
    'least privilege and production only: virtual account checked, validated definition, no demo, no firewall change',
    () {
      expect(
        helper,
        contains(r'New-ClixSellServiceXml $AppDir $DataDir $BindAddress $Port'),
      );
      expect(
        helper,
        contains(r'if ($svc.StartName -ne "NT SERVICE\$ServiceId")'),
      );
      expect(helperCode, isNot(contains('LocalSystem')));
      expect(
        helper,
        contains(
          "'*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' \"NT SERVICE\\\${ServiceId}:(OI)(CI)M\"",
        ),
      );
      expect(helper, isNot(contains('spring.profiles.active=demo')));
      for (final text in [helper, build]) {
        expect(text, isNot(contains('New-NetFirewallRule')));
        expect(text, isNot(contains('netsh')));
      }
      // the only firewall text in setup is the instruction shown to the owner (inside a message), never executed
      final code = pascalCode();
      expect(code, isNot(contains('New-NetFirewallRule')));
      expect(code, isNot(contains('netsh')));
    },
  );

  test(
    'first administrator: backend password rules, password never on a command line or in a log',
    () {
      final user = File(
        'backend/src/main/java/com/clixsell/pos/user/User.java',
      ).readAsStringSync();
      expect(user, contains('MIN_PASSWORD_LENGTH = 8'));
      expect(user, contains('MAX_PASSWORD_BYTES = 72'));
      expect(iss, contains('(Length(P) < 8) or (Length(P) > 72)'));
      final demo = File(
        'backend/src/main/java/com/clixsell/pos/auth/DemoPasswords.java',
      ).readAsStringSync();
      final published = RegExp(
        r'PUBLIC = Set\.of\(([^)]*)\)',
      ).firstMatch(demo)!.group(1)!;
      for (final p in RegExp(
        r'"([^"]+)"',
      ).allMatches(published).map((m) => m.group(1)!)) {
        expect(
          iss,
          contains("(L = '$p')"),
          reason: 'demo password $p must be refused by setup too',
        );
      }
      expect(
        iss,
        contains(
          r'''Params := Params + ' -PasswordFile "' + SecretFile + '"';''',
        ),
      );
      expect(iss, isNot(contains('-Password ')));
      expect(
        helper,
        contains(
          r'Remove-Item -LiteralPath $PasswordFile -Force                          # gone from disk before Java starts',
        ),
      );
      expect(
        helper,
        contains("psi.EnvironmentVariables.Remove('CLIXSELL_ADMIN_PASSWORD')"),
      );
      // the one-time database creation runs only on 127.0.0.1, production profile, and only when no database exists
      final init = helper.substring(
        helper.indexOf(
          'if (-not (Test-Path -LiteralPath \$db)) {\n  # NEW store',
        ),
      );
      expect(
        init,
        contains(
          '--server.address=127.0.0.1 --spring.profiles.active=production --clixsell.demo-data=false --clixsell.db.create-if-missing=true',
        ),
      );
    },
  );

  test(
    'build script: verified layout-2 release, values from release.json, Inno Setup 6.3+, no personal paths',
    () {
      expect(build, contains(r'$problems = Test-ReleaseFolder $ReleasePath'));
      expect(
        build,
        contains(r"if ((Get-ReleaseLayoutVersion $ReleasePath) -lt 2)"),
      );
      expect(build, contains("[version]'6.3'"));
      expect(build, contains(r'"/DVerDir=$verDir"'));
      expect(
        RegExp(
          r'C:\\Users\\',
          caseSensitive: false,
        ).hasMatch(build + iss + helper),
        isFalse,
      );
      expect(
        RegExp(r'^\s*#error ', multiLine: true).allMatches(iss).length,
        6,
        reason: 'every required /D value is enforced',
      );
    },
  );

  test(
    'Pascal code structure: begin/end balanced, every page/function used is defined',
    () {
      final code = pascalCode().toLowerCase();
      final begins = RegExp(r'\bbegin\b').allMatches(code).length;
      final ends = RegExp(r'\bend\b').allMatches(code).length;
      expect(begins, ends);
      for (final fn in [
        'isservermode',
        'iscashiermode',
        'databaseexists',
        'clientconfigexists',
        'bindaddress',
        'runhelper',
      ]) {
        expect(RegExp('function $fn\\(').hasMatch(code), isTrue, reason: fn);
      }
      for (final hook in [
        'initializesetup',
        'initializewizard',
        'shouldskippage',
        'nextbuttonclick',
        'curstepchanged',
        'curuninstallstepchanged',
      ]) {
        expect(
          RegExp('(function|procedure) $hook\\(').hasMatch(code),
          isTrue,
          reason: hook,
        );
      }
    },
  );
}
