import 'dart:io';

import 'package:clixsell_pos/desktop/desktop_config.dart';
import 'package:flutter_test/flutter_test.dart';

/// P-A1: the desktop app's clixsell-client.json (Mode A store server / Mode B cashier).
void main() {
  DesktopConfig parse(String json, {bool windows = true}) =>
      DesktopConfig.parse(
        json,
        directory: windows ? r'C:\ClixSell\App' : '/opt/clixsell',
        windows: windows,
        source: 'test.json',
      );

  test('no file: the server on this computer, never started by the app', () {
    final c = DesktopConfig.defaults('http://localhost:8080/api');
    expect(c.mode, DesktopMode.storeServer);
    expect(c.serverUrl, 'http://localhost:8080/api');
    expect(c.canStartServer, isFalse);
    expect(c.source, isNull);
  });

  test(
    'cashier computer (Mode B): the main computer\'s address, a "server" section is ignored',
    () {
      final c = parse(
        '{"mode":"cashier","serverUrl":"http://192.168.1.20:8080/api",'
        '"server":{"autoStart":true,"database":"C:/x.db"}}',
      );
      expect(c.mode, DesktopMode.cashier);
      expect(c.serverUrl, 'http://192.168.1.20:8080/api');
      expect(c.server, isNull);
      expect(c.canStartServer, isFalse);
    },
  );

  test(
    'store server (Mode A) with auto-start: paths resolved next to the file, Windows separators',
    () {
      final c = parse('''{
      "mode": "store-server",
      "serverUrl": "http://localhost:8180/api/",
      "server": {
        "autoStart": true,
        "jar": "server/clixsell-backend.jar",
        "database": "./demo-data/clixsell-demo.db",
        "logFile": "D:/Logs/server.log",
        "arguments": ["--spring.profiles.active=demo"],
        "environment": {"CLIXSELL_RECEIPT_KEY_FILE": "demo-data/receipt-link.key"}
      }
    }''');
      final s = c.server!;
      expect(
        c.serverUrl,
        'http://localhost:8180/api',
      ); // trailing slash removed
      expect(c.canStartServer, isTrue);
      expect(
        s.java,
        r'C:\ClixSell\App\runtime\bin\javaw.exe',
      ); // the bundled runtime, no console
      expect(s.jar, r'C:\ClixSell\App\server\clixsell-backend.jar');
      expect(s.database, r'C:\ClixSell\App\demo-data\clixsell-demo.db');
      expect(s.logFile, r'D:\Logs\server.log'); // absolute stays absolute
      expect(s.port, 8180);
      expect(s.arguments, ['--spring.profiles.active=demo']);
      expect(s.environment, {
        'CLIXSELL_RECEIPT_KEY_FILE': 'demo-data/receipt-link.key',
      });
    },
  );

  test(
    'address forms: /api added when no path; http(s) only; no credentials or query',
    () {
      expect(
        DesktopConfig.normalizeServerUrl('http://10.0.0.5:8080'),
        'http://10.0.0.5:8080/api',
      );
      expect(
        DesktopConfig.normalizeServerUrl(' https://pos.local/api// '),
        'https://pos.local/api',
      );
      for (final bad in [
        'ftp://x/api',
        'localhost:8080',
        'http://u:p@host/api',
        'http://h/api?x=1',
        '',
      ]) {
        expect(
          () => DesktopConfig.normalizeServerUrl(bad),
          throwsA(isA<DesktopConfigException>()),
          reason: bad,
        );
      }
    },
  );

  test(
    'a file saved with a UTF-8 byte order mark (Notepad / PowerShell 5) is read normally',
    () {
      final c = parse(
        '\uFEFF{"mode":"cashier","serverUrl":"http://192.168.1.20:8080/api"}',
      );
      expect(c.mode, DesktopMode.cashier);
    },
  );

  test('a broken file is reported, never silently replaced by defaults', () {
    for (final (json, words) in [
      ('{not json', 'not valid JSON'),
      ('[1,2]', 'one JSON object'),
      ('{"mode":"kiosk","serverUrl":"http://localhost:8080/api"}', '"mode"'),
      ('{"mode":"cashier"}', '"serverUrl" is missing'),
      (
        '{"serverUrl":"http://localhost:8080/api","server":{"autoStart":"yes"}}',
        'true or false',
      ),
      (
        '{"serverUrl":"http://localhost:8080/api","server":{"autoStart":true}}',
        '"server.database" is missing',
      ),
      (
        '{"serverUrl":"http://localhost:8080/api","server":{"autoStart":true,"database":"d.db","arguments":"x"}}',
        'list',
      ),
    ]) {
      expect(
        () => parse(json),
        throwsA(
          isA<DesktopConfigException>().having(
            (e) => e.message,
            'message',
            contains(words),
          ),
        ),
        reason: json,
      );
    }
  });

  test('auto-start only for a server on THIS computer', () {
    expect(
      () => parse(
        '{"serverUrl":"http://192.168.1.20:8080/api","server":{"autoStart":true,"database":"d.db"}}',
      ),
      throwsA(
        isA<DesktopConfigException>().having(
          (e) => e.message,
          'message',
          contains('192.168.1.20'),
        ),
      ),
    );
    // without auto-start a remote address is fine (the app only connects)
    expect(
      parse(
        '{"serverUrl":"http://192.168.1.20:8080/api","server":{"autoStart":false}}',
      ).canStartServer,
      isFalse,
    );
    expect(
      parse(
        '{"serverUrl":"http://127.0.0.1:8080/api","server":{"autoStart":true,"database":"d.db"}}',
      ).canStartServer,
      isTrue,
    );
  });

  test(
    'no passwords, database creation or other database path through the client file',
    () {
      for (final name in [
        'CLIXSELL_ADMIN_PASSWORD',
        'clixsell_db_create',
        'CLIXSELL_DB_PATH',
      ]) {
        expect(
          () => parse(
            '{"serverUrl":"http://localhost:8080/api","server":{"autoStart":true,"database":"d.db",'
            '"environment":{"$name":"x"}}}',
          ),
          throwsA(
            isA<DesktopConfigException>().having(
              (e) => e.message,
              'message',
              contains(name),
            ),
          ),
        );
      }
    },
  );

  test('Linux/macOS developer builds: forward slashes and runtime/bin/java', () {
    final c = parse(
      '{"serverUrl":"http://localhost:8080/api","server":{"autoStart":true,"database":"data/x.db"}}',
      windows: false,
    );
    expect(c.server!.java, '/opt/clixsell/runtime/bin/java');
    expect(c.server!.database, '/opt/clixsell/data/x.db');
    expect(c.server!.port, 8080);
  });

  test(
    'the release templates in tools/windows_release are valid (service-managed server: no auto-start)',
    () {
      final store = parse(
        File(
          'tools/windows_release/templates/clixsell-client.store-server.json',
        ).readAsStringSync(),
      );
      expect(store.mode, DesktopMode.storeServer);
      expect(store.serverUrl, 'http://127.0.0.1:8080/api');
      expect(store.canStartServer, isFalse);
      final cashier = parse(
        File(
          'tools/windows_release/templates/clixsell-client.cashier.json',
        ).readAsStringSync(),
      );
      expect(cashier.mode, DesktopMode.cashier);
      expect(cashier.canStartServer, isFalse);
    },
  );

  test('the example files in tools/windows_pa1 are valid', () {
    final store = parse(
      File(
        'tools/windows_pa1/clixsell-client.store-server.example.json',
      ).readAsStringSync(),
    );
    expect(store.canStartServer, isTrue);
    expect(store.server!.database, r'C:\ProgramData\ClixSell\data\clixsell.db');
    expect(store.server!.java, r'C:\ClixSell\App\runtime\bin\javaw.exe');
    final cashier = parse(
      File(
        'tools/windows_pa1/clixsell-client.cashier.example.json',
      ).readAsStringSync(),
    );
    expect(cashier.mode, DesktopMode.cashier);
  });
}
