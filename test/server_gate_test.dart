import 'package:clixsell_pos/desktop/desktop_config.dart';
import 'package:clixsell_pos/desktop/desktop_startup_types.dart';
import 'package:clixsell_pos/desktop/server_launcher.dart';
import 'package:clixsell_pos/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:clixsell_pos/screens/startup/server_gate.dart';

import 'support/fake_product_backend.dart';

/// P-A1 desktop start screen: one click on the icon → "Connecting…" → the unchanged ClixSell app;
/// without a server, a clear explanation (Arabic / English) and "Try again".
const _storeServer =
    '{"mode":"store-server","serverUrl":"http://localhost:8080/api","server":{"autoStart":true,'
    '"database":"C:/Data/clixsell.db"}}';
const _cashier =
    '{"mode":"cashier","serverUrl":"http://192.168.1.20:8080/api"}';

class _Server {
  bool up = false;
  int starts = 0;

  /// true: a started server answers at the next check.
  bool startWorks = true;
}

DesktopStartup _startup(String json, _Server server, {Set<String>? files}) {
  final config = DesktopConfig.parse(
    json,
    directory: r'C:\App',
    windows: true,
    source: r'C:\App\clixsell-client.json',
  );
  final existing =
      files ??
      {
        r'C:\App\runtime\bin\javaw.exe',
        r'C:\App\server\clixsell-backend.jar',
        r'C:\Data',
      };
  var time = DateTime(2026);
  return DesktopStartup(
    configPaths: const [r'C:\App\clixsell-client.json'],
    config: config,
    launcher: ServerLauncher(
      config: config,
      probe: () async => server.up,
      startProcess:
          ({
            required executable,
            required arguments,
            required environment,
            required workingDirectory,
          }) async {
            server.starts++;
            if (server.startWorks) server.up = true;
            return 1;
          },
      fileExists: existing.contains,
      directoryExists: existing.contains,
      startTimeout: const Duration(seconds: 5),
      delay: (d) async => time = time.add(d),
      now: () => time,
    ),
  );
}

Future<String?> _pumpGate(
  WidgetTester tester,
  DesktopStartup startup, {
  Locale? locale,
}) async {
  final backend = FakeProductBackend();
  String? usedUrl;
  tester.view.physicalSize = const Size(1366, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ServerGate(
      startup: startup,
      locale: locale,
      builder: (config) {
        usedUrl = config.serverUrl;
        return ClixSellApp(http: backend.newHttp(), initialLocale: locale);
      },
    ),
  );
  await tester.pumpAndSettle();
  return usedUrl;
}

void main() {
  testWidgets(
    'server already running: straight to the normal login screen at the configured address',
    (tester) async {
      final server = _Server()..up = true;
      final url = await _pumpGate(tester, _startup(_storeServer, server));
      expect(find.byKey(const Key('loginUsername')), findsOneWidget);
      expect(find.byKey(const Key('serverGate')), findsNothing);
      expect(url, 'http://localhost:8080/api');
      expect(server.starts, 0);
    },
  );

  testWidgets(
    'store computer, server not running: the app starts it once, then shows login',
    (tester) async {
      final server = _Server();
      await _pumpGate(tester, _startup(_storeServer, server));
      expect(server.starts, 1);
      expect(find.byKey(const Key('loginUsername')), findsOneWidget);
    },
  );

  testWidgets(
    'cashier computer, main computer off: clear message, address, Try again connects later',
    (tester) async {
      final server = _Server();
      await _pumpGate(tester, _startup(_cashier, server));
      expect(
        find.text('Cannot reach the store\'s main computer'),
        findsOneWidget,
      );
      expect(find.text('http://192.168.1.20:8080/api'), findsOneWidget);
      expect(server.starts, 0); // a cashier computer never starts a server
      server.up = true; // the main computer is switched on
      await tester.tap(find.byKey(const Key('serverGateRetry')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('loginUsername')), findsOneWidget);
    },
  );

  testWidgets(
    'Arabic: right to left, Arabic explanation, the address stays left to right',
    (tester) async {
      await _pumpGate(
        tester,
        _startup(_cashier, _Server()),
        locale: const Locale('ar'),
      );
      expect(
        find.text('لا يمكن الوصول إلى جهاز المتجر الرئيسي'),
        findsOneWidget,
      );
      expect(find.text('إعادة المحاولة'), findsOneWidget);
      expect(
        Directionality.of(
          tester.element(find.byKey(const Key('serverGateTitle'))),
        ),
        TextDirection.rtl,
      );
      expect(
        Directionality.of(
          tester.element(find.text('http://192.168.1.20:8080/api')),
        ),
        TextDirection.ltr,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'missing server program: says so with the path; nothing started',
    (tester) async {
      final server = _Server();
      await _pumpGate(
        tester,
        _startup(
          _storeServer,
          server,
          files: {r'C:\App\runtime\bin\javaw.exe', r'C:\Data'},
        ),
      );
      expect(
        find.text('The ClixSell server program was not found'),
        findsOneWidget,
      );
      expect(find.text(r'C:\App\server\clixsell-backend.jar'), findsOneWidget);
      expect(server.starts, 0);
    },
  );

  testWidgets('server started but not answering: time-out message', (
    tester,
  ) async {
    final server = _Server()..startWorks = false;
    await _pumpGate(tester, _startup(_storeServer, server));
    expect(
      find.text('The ClixSell server did not start in time'),
      findsOneWidget,
    );
    expect(server.starts, 1);
  });

  testWidgets(
    'broken settings file: reported with where it was looked for; no Try again, nothing started',
    (tester) async {
      await _pumpGate(
        tester,
        const DesktopStartup(
          configPaths: [
            r'C:\App\clixsell-client.json',
            r'C:\ProgramData\ClixSell\config\clixsell-client.json',
          ],
          error: 'The file is not valid JSON (Unexpected character).',
        ),
      );
      expect(
        find.text('The ClixSell settings file has a problem'),
        findsOneWidget,
      );
      expect(find.textContaining('not valid JSON'), findsOneWidget);
      expect(
        find.textContaining(r'C:\ProgramData\ClixSell\config'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('serverGateRetry')), findsNothing);
    },
  );

  testWidgets(
    'the start screen fits the minimum window (1024x640) and a small one without overflow',
    (tester) async {
      for (final size in const [Size(1024, 640), Size(800, 600)]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        await tester.pumpWidget(
          ServerGate(
            key: UniqueKey(),
            startup: const DesktopStartup(
              configPaths: ['a', 'b', 'c'],
              error: 'x',
            ),
            builder: (_) => const SizedBox(),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: '$size');
      }
      tester.view.reset();
    },
  );
}
