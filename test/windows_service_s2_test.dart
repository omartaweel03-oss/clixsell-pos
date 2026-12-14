import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// P-A2.2 S2: safety rules of the PRODUCTION Windows service files (tools/windows_service) and of their
/// packaging in the release builder. Mirrors Test-ClixSellServiceXml so the rules hold on every run.
void main() {
  const dir = 'tools/windows_service';
  final template = File('$dir/ClixSellServer.xml.template').readAsStringSync();
  // the definition itself, without any XML comments (they explain settings and may name forbidden values)
  final body = template
      .substring(template.indexOf('<service>'))
      .replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');

  final common = File('$dir/ClixSellService.Common.ps1').readAsStringSync();
  final lock =
      jsonDecode(File('$dir/winsw.lock.json').readAsStringSync())
          as Map<String, dynamic>;
  final build = File(
    'tools/windows_release/Build-ClixSellRelease.ps1',
  ).readAsStringSync();
  final releaseCommon = File(
    'tools/windows_release/ClixSellRelease.Common.ps1',
  ).readAsStringSync();

  String el(String xml, String name) {
    final m = RegExp('<$name>([^<]*)</$name>').firstMatch(xml);
    expect(m, isNotNull, reason: '<$name> missing');
    return m!.group(1)!.trim();
  }

  String render({
    String app = r'C:\Program Files\ClixSell',
    String data = r'C:\ProgramData\ClixSell',
    String bind = '127.0.0.1',
  }) {
    String esc(String v) => const HtmlEscape(HtmlEscapeMode.element).convert(v);
    return template
        .replaceAll('{{APP_DIR}}', esc(app))
        .replaceAll('{{DATA_DIR}}', esc(data))
        .replaceAll('{{BIND_ADDRESS}}', bind)
        .replaceAll('{{PORT}}', '8080');
  }

  /// Minimal well-formedness check: every opened tag is closed in order (comments skipped).
  void expectBalanced(String xml) {
    final stack = <String>[];
    final noComments = xml.replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
    for (final m in RegExp(
      r'<(/?)([A-Za-z]+)[^>]*?(/?)>',
    ).allMatches(noComments)) {
      if (m.group(3) == '/') continue; // <x/>
      if (m.group(1) == '/') {
        expect(
          stack.isNotEmpty && stack.removeLast() == m.group(2),
          isTrue,
          reason: 'unbalanced </${m.group(2)}>',
        );
      } else {
        stack.add(m.group(2)!);
      }
    }
    expect(stack, isEmpty);
  }

  test(
    'starts with Windows (at once, not delayed) as ClixSellServer under a virtual account, never LocalSystem, no password',
    () {
      expect(el(body, 'id'), 'ClixSellServer');
      expect(el(body, 'startmode'), 'Automatic');
      // real Windows test 2026-12-14: with the delayed start the app found no server for ~2 minutes after
      // logon. WinSW 2.12 treats the element's presence as "delayed", so it must be absent.
      expect(body, isNot(contains('<delayedAutoStart')));
      expect(el(body, 'domain'), 'NT SERVICE');
      expect(el(body, 'user'), 'ClixSellServer');
      expect(body, isNot(contains('<password')));
      expect(body, isNot(contains('LocalSystem')));
    },
  );

  test(
    'bundled java.exe from the versioned program folder, hidden console, graceful stop, bounded restarts',
    () {
      expect(
        el(body, 'executable'),
        r'{{APP_DIR}}\current\runtime\bin\java.exe',
      );
      expect(body, isNot(contains('javaw')));
      expect(el(body, 'hidewindow'), 'true');
      expect(el(body, 'stoptimeout'), '45 sec');
      final actions = RegExp(
        r'<onfailure action="(\w+)"',
      ).allMatches(body).map((m) => m.group(1)).toList();
      expect(actions, ['restart', 'restart', 'restart', 'none']);
      expect(el(body, 'resetfailure'), '1 hour');
    },
  );

  test(
    'production only: demo, database creation and demo passwords switched off on the command line',
    () {
      final args = el(body, 'arguments');
      for (final flag in [
        '--spring.profiles.active=production',
        '--clixsell.demo-data=false',
        '--clixsell.db.create-if-missing=false',
        '--clixsell.system-admin.allow-demo-password=false',
        '--server.address={{BIND_ADDRESS}}',
        r'-jar "{{APP_DIR}}\current\server\clixsell-backend.jar"',
      ]) {
        expect(args, contains(flag));
      }
      expect(
        RegExp(
          r'demo(?!-data=false|-password=false)',
          caseSensitive: false,
        ).hasMatch(body),
        isFalse,
      );
      for (final bad in [
        'CLIXSELL_ADMIN_PASSWORD',
        'CLIXSELL_DB_CREATE',
        'SPRING_PROFILES_ACTIVE',
      ]) {
        expect(body, isNot(contains(bad)));
      }
    },
  );

  test(
    'store data, keys and logs under DATA_DIR (ProgramData), never under the program folder; logs capped',
    () {
      expect(
        body,
        contains(
          r'<env name="CLIXSELL_DB_PATH" value="{{DATA_DIR}}\data\clixsell.db"/>',
        ),
      );
      expect(
        body,
        contains(
          r'<env name="CLIXSELL_RECEIPT_KEY_FILE" value="{{DATA_DIR}}\keys\receipt-link.key"/>',
        ),
      );
      expect(el(body, 'logpath'), r'{{DATA_DIR}}\logs');
      expect(el(body, 'workingdirectory'), r'{{DATA_DIR}}\data');
      final args = el(body, 'arguments');
      expect(args, contains(r'"--clixsell.backup.dir={{DATA_DIR}}\backups"'));
      expect(
        args,
        contains('--logging.logback.rollingpolicy.total-size-cap=500MB'),
      );
      expect(
        RegExp(r'\{\{APP_DIR\}\}\\(data|keys|logs|backups)').hasMatch(body),
        isFalse,
      );
    },
  );

  test('renders to well-formed XML for both modes, with paths XML-escaped', () {
    for (final bind in ['127.0.0.1', '0.0.0.0']) {
      final xml = render(bind: bind);
      expect(xml, isNot(contains('{{')));
      expectBalanced(xml);
      expect(xml, contains('--server.address=$bind '));
    }
    final amp = render(app: r'C:\Apps & Tools\ClixSell');
    expect(
      amp,
      contains(r'C:\Apps &amp; Tools\ClixSell\current\runtime\bin\java.exe'),
    );
    expectBalanced(amp);
    // only these placeholders, none in the comment (a literal one there would break the filled-in check)
    expect(
      RegExp(
        r'\{\{[A-Z_]+\}\}',
      ).allMatches(template).map((m) => m.group(0)).toSet(),
      {'{{APP_DIR}}', '{{DATA_DIR}}', '{{BIND_ADDRESS}}', '{{PORT}}'},
    );
    expect(
      template.substring(0, template.indexOf('<service>')),
      isNot(contains('{{')),
    );
  });

  test(
    'WinSW is pinned to the official 2.12.0 file with its MIT licence; unsigned is recorded, not hidden',
    () {
      expect(lock['product'], 'WinSW');
      expect(lock['version'], '2.12.0');
      expect(
        lock['url'],
        'https://github.com/winsw/winsw/releases/download/v2.12.0/WinSW-x64.exe',
      );
      expect(lock['sha256'], matches(RegExp(r'^[0-9a-f]{64}$')));
      expect(lock['size'], 18243033);
      expect(lock['authenticode'], 'unsigned');
      expect(lock['license'], 'MIT');
      final licence = File('$dir/${lock['licenseFile']}').readAsStringSync();
      expect(licence, startsWith('MIT License'));
      expect(licence, contains('Permission is hereby granted, free of charge'));
    },
  );

  test(
    'the PowerShell validator enforces the same rules and refuses data inside the program folder',
    () {
      for (final rule in [
        "startmode must be Automatic",
        'serviceaccount missing: WinSW would install it as LocalSystem',
        'a password element is not allowed',
        "executable must be",
        "stoptimeout must be at least '35 sec'",
        'bounded restarts',
        '--spring.profiles.active=production',
        'must not be inside the program folder',
        "'127.0.0.1', '0.0.0.0'",
      ]) {
        expect(common, contains(rule), reason: rule);
      }
    },
  );

  test(
    'validator word checks ignore comments (the template comment names forbidden values on purpose)',
    () {
      final comment = template.substring(0, template.indexOf('<service>'));
      // the comment really does mention them, so a whole-file check would refuse every valid definition
      expect(comment, contains('SPRING_PROFILES_ACTIVE'));
      expect(
        common,
        contains(r"$def = [regex]::Replace($Xml, '<!--[\s\S]*?-->', '')"),
      );
      for (final check in [
        r"$def -match '(?i)<password'",
        r"$def -match '(?i)demo(",
        r'if ($def -match $bad)',
      ]) {
        expect(common, contains(check), reason: check);
      }
      expect(
        RegExp(
          r'\$Xml -match \$bad|\$Xml -match .\(\?i\)(demo|<password)',
        ).hasMatch(common),
        isFalse,
      );
    },
  );

  test(
    'release builder: service files from the SAME commit, WinSW checked against the pin, self-test of the template',
    () {
      expect(
        build,
        contains(r"$svcSrc = Join-Path $src 'tools\windows_service'"),
      );
      expect(
        build,
        contains(
          r'if ($winswHash -ne $lock.sha256 -or $winswSize -ne [long]$lock.size)',
        ),
      );
      expect(
        build,
        contains(
          "Copy-Item -LiteralPath \$winswFile -Destination (Join-Path \$svcOut 'ClixSellServer.exe')",
        ),
      );
      expect(
        build,
        contains(
          'The service checks accepted store data inside the program folder.',
        ),
      );
      expect(build, contains('layoutVersion = 3'));
      // no developer-specific paths
      expect(
        RegExp(r'C:\\Users\\', caseSensitive: false).hasMatch(build),
        isFalse,
      );
    },
  );

  test(
    'release verifier: layout 2 needs the service files and the pinned WinSW; a filled-in definition is forbidden',
    () {
      for (final f in [
        'service/ClixSellServer.exe',
        'service/ClixSellServer.xml.template',
        'service/WinSW-LICENSE.txt',
      ]) {
        expect(releaseCommon, contains("'$f'"));
      }
      expect(
        releaseCommon,
        contains(
          "'ClixSellServer.xml', 'clixsell-client.json', 'installation.json'",
        ),
      );
      expect(
        releaseCommon,
        contains(r"$info.PSObject.Properties['layoutVersion']"),
      ); // P-A2.1 releases stay valid
    },
  );
}
