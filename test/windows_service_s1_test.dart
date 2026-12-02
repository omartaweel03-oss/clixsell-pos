import 'dart:io';

import 'package:clixsell_pos/desktop/desktop_config.dart';
import 'package:flutter_test/flutter_test.dart';

/// P-A2.2 S1: safety rules of the TEMPORARY WinSW test service files (tools/windows_service_s1).
/// Checked on every test run so a later edit cannot quietly make the test service start with Windows,
/// listen on the network, use the console-less javaw.exe (which WinSW would kill instead of stopping
/// gracefully) or touch anything but its own demo data.
void main() {
  final dir = 'tools/windows_service_s1';
  final template = File('$dir/ClixSellS1Test.xml.template').readAsStringSync();
  final common = File('$dir/S1.Common.ps1').readAsStringSync();
  final install = File(
    '$dir/Install-ClixSellS1TestService.ps1',
  ).readAsStringSync();

  String element(String name) {
    final m = RegExp('<$name>([^<]*)</$name>').firstMatch(template);
    expect(m, isNotNull, reason: '<$name> missing');
    return m!.group(1)!.trim();
  }

  test(
    'manual start only (WinSW default would be Automatic), no delayed auto start',
    () {
      expect(element('startmode'), 'Manual');
      expect(template, isNot(contains('<delayedAutoStart')));
    },
  );

  test(
    'java.exe with a hidden console: WinSW stops it with Ctrl+C -> Spring graceful shutdown',
    () {
      expect(element('executable'), '{{JAVA_EXE}}');
      expect(install, contains(r"runtime\bin\java.exe"));
      expect(install, isNot(contains('javaw.exe')));
      expect(element('hidewindow'), 'true');
      expect(
        element('stoptimeout'),
        '45 sec',
      ); // longer than Spring Boot's 30 s graceful phase
    },
  );

  test(
    'local only, demo profile, separate port and trial folder; restart after a crash',
    () {
      final args = element('arguments');
      expect(args, contains('--server.address=127.0.0.1'));
      expect(args, contains('--server.port={{PORT}}'));
      expect(args, contains('--spring.profiles.active=demo'));
      expect(
        RegExp(
          r'<env name="CLIXSELL_DB_PATH" value="\{\{TRIAL\}\}\\demo-data\\',
        ).hasMatch(template),
        isTrue,
      );
      expect(
        template,
        contains('<onfailure action="restart" delay="10 sec"/>'),
      );
      expect(common, contains(r"$script:S1Port        = 8480"));
      expect(common, contains(r"$script:S1ServiceId   = 'ClixSellS1Test'"));
      expect(
        common,
        contains(r"$script:S1TrialRoot   = 'C:\ClixSell\service-test-s1'"),
      );
      for (final port in ['8080', '8180', '8280', '8380']) {
        expect(common, isNot(contains('S1Port        = $port')));
      }
    },
  );

  test(
    'no secrets, no database creation flag, no firewall or service account changes',
    () {
      for (final forbidden in [
        'CLIXSELL_ADMIN_PASSWORD',
        'CLIXSELL_DB_CREATE',
        '<serviceaccount',
        '<password',
      ]) {
        expect(template, isNot(contains(forbidden)), reason: forbidden);
      }
      for (final file in Directory(dir).listSync().whereType<File>()) {
        final text = file.readAsStringSync();
        expect(text, isNot(contains('New-NetFirewallRule')), reason: file.path);
        expect(text, isNot(contains('netsh advfirewall')), reason: file.path);
        expect(
          text,
          isNot(contains('StartupType Automatic')),
          reason: file.path,
        );
      }
      // the only placeholders are the ones the installer fills
      expect(
        RegExp(
          r'\{\{[^}]*\}\}',
        ).allMatches(template).map((m) => m.group(0)).toSet(),
        {
          '{{SERVICE_ID}}',
          '{{SERVICE_NAME}}',
          '{{PORT}}',
          '{{JAVA_EXE}}',
          '{{JAR}}',
          '{{TRIAL}}',
        },
      );
    },
  );

  test(
    'the app settings for the S1 test only connect (never start a server) to 127.0.0.1:8480',
    () {
      final c = DesktopConfig.parse(
        File('$dir/clixsell-client.s1-test.json').readAsStringSync(),
        directory: r'C:\x',
        windows: true,
      );
      expect(c.mode, DesktopMode.storeServer);
      expect(c.serverUrl, 'http://127.0.0.1:8480/api');
      expect(c.canStartServer, isFalse);
    },
  );
}
