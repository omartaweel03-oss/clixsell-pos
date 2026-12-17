import 'package:clixsell_pos/mobile/camera/scanner_camera.dart';
import 'package:clixsell_pos/mobile/mobile_app.dart';
import 'package:clixsell_pos/mobile/mobile_config.dart';
import 'package:clixsell_pos/mobile/phone_link.dart';
import 'package:clixsell_pos/mobile/server_settings.dart';
import 'package:clixsell_pos/models/product.dart';
import 'package:clixsell_pos/models/product_category.dart';
import 'package:clixsell_pos/services/api_http.dart';
import 'package:clixsell_pos/services/pos_link_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_mobile_server.dart';

/// The Android companion app: server setup, sign-in (System Admin refused), home, barcode scanning,
/// pairing with the desktop POS, confirmation and the invoice transfer, settings, Arabic / RTL,
/// small screens and connection problems. Camera and server are fakes; no device is involved.

const _server = 'http://192.168.1.20:8080/api';

class _Cams {
  final List<FakeScannerCamera> made = [];
  CameraProblem? nextProblem;

  ScannerCamera call(ScanMode mode) {
    final c = FakeScannerCamera(mode)..problem = nextProblem;
    made.add(c);
    return c;
  }

  FakeScannerCamera get last => made.last;
}

PhoneLink _fastLink(PosLinkClient api) => PhoneLink(
  api,
  autoRefresh: false,
  statusEvery: const Duration(milliseconds: 10),
  confirmWithin: const Duration(milliseconds: 200),
);

Future<void> _start(
  WidgetTester tester,
  FakeMobileServer server,
  _Cams cams, {
  bool saved = true,
  Locale? locale,
  Size size = const Size(400, 800),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues(
    saved ? {'clixsell.mobile.serverUrl': _server} : {},
  );
  await tester.pumpWidget(
    MobileApp(
      client: server.client(),
      cameraFactory: cams.call,
      initialLocale: locale,
      linkFactory: _fastLink,
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _login(
  WidgetTester tester, {
  String user = 'shini.cashier',
  String pass = 'Cashier-Pass-1',
}) async {
  await tester.enterText(find.byKey(const Key('mobileUsername')), user);
  await tester.enterText(find.byKey(const Key('mobilePassword')), pass);
  await tester.tap(find.byKey(const Key('mobileSignIn')));
  await tester.pumpAndSettle();
}

Future<void> _pair(WidgetTester tester, _Cams cams) async {
  await tester.tap(find.byKey(const Key('actionPair')));
  await tester.pumpAndSettle();
  cams.last.emit(
    'CLIXSELL-PAIR:1:pairing-0000000000000001:secret-00000000000001',
  );
  await tester.pumpAndSettle();
}

Future<void> _scanMilk(WidgetTester tester, _Cams cams) async {
  await tester.tap(find.byKey(const Key('actionScan')));
  await tester.pumpAndSettle();
  cams.last.emit('4006381333931');
  await tester.pumpAndSettle();
}

/// Sends from the confirmation screen; the phone waits for the desktop in real time (short in tests).
Future<void> _send(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('confirmSend')));
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 400)),
  );
  await tester.pumpAndSettle();
}

Product _milk() => Product(
  id: '1',
  name: 'Milk',
  barcode: '4006381333931',
  category: ProductCategory.dairy,
  price: 5.5,
  quantity: 12,
  minStockLevel: 1,
  supplier: 'Co',
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

void main() {
  group('server address', () {
    test(
      'demo build: plain HTTP only to private network addresses; /api added',
      () {
        expect(
          ServerAddress.parse('192.168.1.20:8080', demo: true).$1!.url,
          'http://192.168.1.20:8080/api',
        );
        expect(
          ServerAddress.parse(
            ' http://10.0.2.2:8080/api/ ',
            demo: true,
          ).$1!.url,
          'http://10.0.2.2:8080/api',
        );
        expect(
          ServerAddress.parse('http://172.20.0.5:8080', demo: true).$1,
          isNotNull,
        );
        expect(
          ServerAddress.parse('http://8.8.8.8:8080/api', demo: true).$2,
          ServerAddressError.httpPrivateOnly,
        );
        expect(
          ServerAddress.parse('http://shop.example.com/api', demo: true).$2,
          ServerAddressError.httpPrivateOnly,
        );
        expect(
          ServerAddress.parse('http://172.32.0.1/api', demo: true).$2,
          ServerAddressError.httpPrivateOnly,
        );
        expect(
          ServerAddress.parse('https://shop.example.com', demo: true).$1!.url,
          'https://shop.example.com/api',
        );
      },
    );

    test('production build: HTTPS only', () {
      expect(
        ServerAddress.parse('http://192.168.1.20:8080/api', demo: false).$2,
        ServerAddressError.httpsRequired,
      );
      expect(
        ServerAddress.parse('shop.example.com', demo: false).$1!.url,
        'https://shop.example.com/api',
      );
    });

    test('malformed addresses are refused', () {
      for (final bad in [
        '',
        'ftp://x/api',
        'http://',
        'http://a b/api',
        'http://u:p@10.0.0.1/api',
        'http://10.0.0.1/other',
        'http://10.0.0.1/api?x=1',
        'http://999.1.1.1/api',
      ]) {
        expect(ServerAddress.parse(bad, demo: true).$1, isNull, reason: bad);
      }
    });

    test('readiness: UP, STARTING, unreachable, not ClixSell', () async {
      final s = FakeMobileServer();
      expect(await probeServer(s.client(), _server), ServerProbe.ready);
      s.health = 'STARTING';
      expect(await probeServer(s.client(), _server), ServerProbe.starting);
      s.healthOffline = true;
      expect(await probeServer(s.client(), _server), ServerProbe.unreachable);
      s.healthOffline = false;
      expect(
        await probeServer(s.client(), 'http://192.168.1.20:8080/nothing'),
        ServerProbe.notClixSell,
      );
    });
  });

  group('first start and sign-in', () {
    testWidgets(
      'server setup checks the address and the server before saving',
      (tester) async {
        final server = FakeMobileServer();
        await _start(tester, server, _Cams(), saved: false);
        expect(find.byKey(const Key('serverField')), findsOneWidget);
        await tester.enterText(
          find.byKey(const Key('serverField')),
          'http://8.8.8.8/api',
        );
        await tester.tap(find.byKey(const Key('serverSave')));
        await tester.pumpAndSettle();
        expect(
          find.textContaining('only for private network addresses'),
          findsOneWidget,
        );

        server.health = 'STARTING';
        await tester.enterText(
          find.byKey(const Key('serverField')),
          '192.168.1.20:8080',
        );
        await tester.tap(find.byKey(const Key('serverSave')));
        await tester.pumpAndSettle();
        expect(find.textContaining('starting'), findsOneWidget);
        expect(find.byKey(const Key('mobileSignIn')), findsNothing);

        server.offline = true;
        await tester.tap(find.byKey(const Key('serverTest')));
        await tester.pumpAndSettle();
        expect(find.textContaining('Cannot reach the server'), findsOneWidget);

        server.offline = false;
        server.health = 'UP';
        await tester.tap(find.byKey(const Key('serverSave')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobileSignIn')), findsOneWidget);
        expect(find.text(_server), findsOneWidget);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('clixsell.mobile.serverUrl'), _server);
      },
    );

    testWidgets(
      'wrong password, then the cashier signs in; the password is never stored',
      (tester) async {
        final server = FakeMobileServer();
        await _start(tester, server, _Cams());
        await _login(tester, pass: 'wrong');
        expect(find.byKey(const Key('mobileLoginError')), findsOneWidget);
        await _login(tester);
        expect(find.text('Hello, Lina Saleh'), findsOneWidget);
        expect(find.text('Store: Shini Supermarket'), findsOneWidget);
        final prefs = await SharedPreferences.getInstance();
        for (final k in prefs.getKeys()) {
          final v = '${prefs.get(k)}';
          expect(v, isNot(contains('Cashier-Pass-1')));
          expect(v, isNot(contains('token-')));
        }
      },
    );

    testWidgets('the System Admin cannot use the mobile app', (tester) async {
      final server = FakeMobileServer();
      await _start(tester, server, _Cams());
      await _login(tester, user: 'sysadmin', pass: 'Sys-Pass-1');
      expect(
        find.textContaining('System Admin account cannot use the mobile app'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('homeHello')), findsNothing);
      expect(server.logouts, 1);
    });

    testWidgets(
      'the home screen has the companion actions only; unavailable features say why',
      (tester) async {
        await _start(tester, FakeMobileServer(), _Cams());
        await _login(tester);
        for (final k in [
          'actionScan',
          'actionPhoto',
          'actionPair',
          'actionRequests',
          'actionSettings',
        ]) {
          expect(find.byKey(Key(k)), findsOneWidget, reason: k);
        }
        // no desktop modules
        for (final t in [
          'Reports',
          'Suppliers',
          'Complete Sale',
          'Inventory',
        ]) {
          expect(find.text(t), findsNothing, reason: t);
        }
        // Product requests and photo identification depend on the store server (here: an older server
        // without product requests, and no AI key on the server): each says so and explains why
        expect(find.text('Store server must be updated'), findsOneWidget);
        expect(find.text('Not set up on the store server'), findsOneWidget);
        await tester.tap(find.byKey(const Key('actionPhoto')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('aiUnavailableDialog')), findsOneWidget);
        expect(
          find.textContaining('not set up on the store server yet'),
          findsOneWidget,
        );
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('actionRequests')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('requestsUnavailableDialog')), findsOneWidget);
        expect(find.textContaining('older version without product requests'), findsOneWidget);
      },
    );

    testWidgets('logout ends the desktop link and returns to sign-in', (
      tester,
    ) async {
      final server = FakeMobileServer();
      final cams = _Cams();
      await _start(tester, server, cams);
      await _login(tester);
      await _pair(tester, cams);
      await tester.tap(find.byKey(const Key('homeLogout')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mobileSignIn')), findsOneWidget);
      expect(server.logouts, 1);
      expect(server.disconnects, 1);
    });

    testWidgets(
      'an ended session (401) returns to sign-in with an explanation',
      (tester) async {
        final server = FakeMobileServer();
        final cams = _Cams();
        await _start(tester, server, cams);
        await _login(tester);
        await _pair(tester, cams);
        server.stateUnauthorized = true;
        await _scanMilk(tester, cams);
        await tester.tap(find.byKey(const Key('confirmSend')));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('mobileSignIn')), findsOneWidget);
        expect(find.textContaining('session ended'), findsOneWidget);
      },
    );

    testWidgets('settings: language, server, build, logout', (tester) async {
      await _start(tester, FakeMobileServer(), _Cams());
      await _login(tester);
      await tester.tap(find.byKey(const Key('actionSettings')));
      await tester.pumpAndSettle();
      expect(find.text(_server), findsOneWidget);
      expect(find.textContaining('Lina Saleh'), findsOneWidget);
      await tester.tap(find.byKey(const Key('settingsLanguage')));
      await tester.pumpAndSettle();
      expect(find.text('الإعدادات'), findsOneWidget);
      expect(
        Directionality.of(
          tester.element(find.byKey(const Key('settingsLogout'))),
        ),
        TextDirection.rtl,
      );
      await tester.tap(find.byKey(const Key('settingsLogout')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mobileSignIn')), findsOneWidget);
    });
  });

  group('scanning', () {
    testWidgets(
      'a scanned barcode finds the real product; the confirmation shows price and stock, never cost',
      (tester) async {
        final server = FakeMobileServer();
        final cams = _Cams();
        await _start(tester, server, cams);
        await _login(tester);
        await _scanMilk(tester, cams);
        expect(cams.made.first.mode, ScanMode.productBarcode);
        expect(find.text('Jericho Milk 1L'), findsOneWidget);
        expect(find.text('₪ 5.50'), findsOneWidget);
        expect(find.text('12'), findsOneWidget);
        expect(find.textContaining('Cost'), findsNothing);
        expect(
          server.requests.where((r) => r.contains('by-barcode')),
          hasLength(1),
        );
      },
    );

    testWidgets(
      'not found and invalid barcodes are explained; pairing codes are never looked up',
      (tester) async {
        final server = FakeMobileServer();
        final cams = _Cams();
        await _start(tester, server, cams);
        await _login(tester);
        await tester.tap(find.byKey(const Key('actionScan')));
        await tester.pumpAndSettle();
        cams.last.emit('96385074', 'EAN_8');
        await tester.pumpAndSettle();
        expect(find.textContaining('No product with barcode'), findsOneWidget);
        cams.last.emit('ABC-1', 'CODE_128');
        await tester.pumpAndSettle();
        expect(find.textContaining('is not a product barcode'), findsOneWidget);
        final before = server.lookups;
        cams.last.emit(
          'CLIXSELL-PAIR:1:pairing-0000000000000001:secret-00000000000001',
          'CODE_128',
        );
        await tester.pumpAndSettle();
        expect(server.lookups, before);
      },
    );

    testWidgets('the same code seen again at once is looked up only once', (
      tester,
    ) async {
      final server = FakeMobileServer();
      final cams = _Cams();
      await _start(tester, server, cams);
      await _login(tester);
      await tester.tap(find.byKey(const Key('actionScan')));
      await tester.pumpAndSettle();
      cams.last.emit('96385074', 'EAN_8');
      cams.last.emit('96385074', 'EAN_8');
      await tester.pumpAndSettle();
      cams.last.emit('96385074', 'EAN_8');
      await tester.pumpAndSettle();
      expect(server.lookups, 1);
    });

    testWidgets('typing a barcode works without the camera; flash toggles', (
      tester,
    ) async {
      final cams = _Cams();
      await _start(tester, FakeMobileServer(), cams);
      await _login(tester);
      await tester.tap(find.byKey(const Key('actionScan')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('torchButton')));
      expect(cams.last.torch, 1);
      await tester.tap(find.byKey(const Key('manualBarcode')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('manualBarcodeField')),
        '4006381333931',
      );
      await tester.tap(find.byKey(const Key('manualBarcodeSearch')));
      await tester.pumpAndSettle();
      expect(find.text('Jericho Milk 1L'), findsOneWidget);
    });

    testWidgets(
      'camera permission denied and no camera: explained, with a retry',
      (tester) async {
        final cams = _Cams()..nextProblem = CameraProblem.permissionDenied;
        await _start(tester, FakeMobileServer(), cams);
        await _login(tester);
        await tester.tap(find.byKey(const Key('actionScan')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('cameraProblem-permissionDenied')),
          findsOneWidget,
        );
        expect(find.textContaining('Camera permission is off'), findsOneWidget);
        final startsBefore = cams.last.starts;
        cams.last.problem = null; // the user allowed it in Settings
        await tester.tap(find.byKey(const Key('cameraRetry')));
        await tester.pumpAndSettle();
        expect(cams.last.starts, startsBefore + 1);
        expect(find.byKey(const Key('fakeCamera')), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(
          cams.last.disposed,
          isTrue,
          reason: 'the camera is released when the screen closes',
        );

        cams.nextProblem = CameraProblem.unavailable;
        await tester.tap(find.byKey(const Key('actionScan')));
        await tester.pumpAndSettle();
        expect(find.textContaining('No camera is available'), findsOneWidget);
      },
    );
  });

  group('pairing and transfer', () {
    testWidgets(
      'a QR that is not a ClixSell code is refused; the right one connects',
      (tester) async {
        final server = FakeMobileServer();
        final cams = _Cams();
        await _start(tester, server, cams);
        await _login(tester);
        expect(find.text('Not connected to a desktop POS'), findsOneWidget);
        await tester.tap(find.byKey(const Key('actionPair')));
        await tester.pumpAndSettle();
        expect(cams.last.mode, ScanMode.pairingQr);
        cams.last.emit('https://example.com/something');
        await tester.pumpAndSettle();
        expect(
          find.text('This is not a ClixSell connection code.'),
          findsOneWidget,
        );
        expect(server.requests.where((r) => r.contains('/pair')), isEmpty);
        cams.last.emit(
          'CLIXSELL-PAIR:1:pairing-0000000000000001:secret-00000000000001',
        );
        await tester.pumpAndSettle();
        expect(find.text('Connected to the POS of Lina Saleh'), findsOneWidget);
        expect(find.text('Ready to receive products'), findsOneWidget);
      },
    );

    testWidgets('pairing errors are explained (expired, other account)', (
      tester,
    ) async {
      final server = FakeMobileServer()..pairError = 'PAIRING_EXPIRED';
      final cams = _Cams();
      await _start(tester, server, cams);
      await _login(tester);
      await _pair(tester, cams);
      expect(find.textContaining('The code expired'), findsOneWidget);
      server.pairError = 'DIFFERENT_ACCOUNT';
      cams.last.emit(
        'CLIXSELL-PAIR:1:pairing-0000000000000002:secret-00000000000002',
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('same account as the desktop POS'),
        findsOneWidget,
      );
    });

    testWidgets(
      'confirm → send → the desktop added it; the phone shows the result',
      (tester) async {
        final server = FakeMobileServer();
        final cams = _Cams();
        await _start(tester, server, cams);
        await _login(tester);
        await _pair(tester, cams);
        await _scanMilk(tester, cams);
        await tester.tap(find.byKey(const Key('qtyPlus')));
        await tester.tap(find.byKey(const Key('qtyPlus')));
        await tester.pump();
        expect(find.text('3'), findsOneWidget);
        await _send(tester);
        expect(find.byKey(const Key('sendResult-added')), findsOneWidget);
        expect(
          find.textContaining('× 3 was added to the desktop invoice'),
          findsOneWidget,
        );
        final t = server.transfers.single;
        expect(
          t['cartId'],
          server.cartId,
          reason: 'sent to the invoice open on the desktop',
        );
        expect(t['productId'], 1);
        expect(t['quantity'], 3);
        expect(
          t.containsKey('price'),
          isFalse,
          reason: 'the phone never sends a price',
        );
        expect(
          find.byKey(const Key('confirmSend')),
          findsNothing,
          reason: 'no second send of the same item',
        );
      },
    );

    testWidgets('without a desktop connection the product cannot be sent', (
      tester,
    ) async {
      final cams = _Cams();
      await _start(tester, FakeMobileServer(), cams);
      await _login(tester);
      await _scanMilk(tester, cams);
      expect(find.byKey(const Key('confirmMustPair')), findsOneWidget);
      await tester.tap(find.byKey(const Key('confirmSend')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sendResult-notPaired')), findsOneWidget);
    });

    testWidgets(
      'refusals: stock limit, invoice changed, payment in progress, desktop offline',
      (tester) async {
        final server = FakeMobileServer();
        final cams = _Cams();
        await _start(tester, server, cams);
        await _login(tester);
        await _pair(tester, cams);
        await _scanMilk(tester, cams);

        server.desktopOutcome = 'STOCK_LIMIT';
        await _send(tester);
        expect(find.textContaining('not enough stock'), findsOneWidget);

        server.desktopOutcome = 'ADDED';
        server.sendError = 'STALE_CART';
        await _send(tester);
        expect(find.textContaining('desktop invoice changed'), findsOneWidget);

        server.sendError = null;
        server.accepting = false;
        await _send(tester);
        expect(find.textContaining('taking a payment'), findsOneWidget);

        server.accepting = true;
        server.desktopOnline = false;
        await _send(tester);
        expect(find.textContaining('not answering'), findsOneWidget);
        expect(
          server.transfers.where((t) => true).length,
          1,
          reason: 'only the stock-limit attempt was queued',
        );
      },
    );

    testWidgets(
      'the product stays bound to the invoice it was confirmed for: a changed invoice is refused, '
      'and only "Send to the new invoice" sends it to the new one',
      (tester) async {
        final server = FakeMobileServer();
        final cams = _Cams();
        await _start(tester, server, cams);
        await _login(tester);
        await _pair(tester, cams);
        final first = server.cartId;
        await _scanMilk(tester, cams);
        // the desktop completed the sale while the confirmation screen was open
        server.cartId = 'cart-00000000-0000-4000-8000-000000000002';
        await _send(tester);
        expect(find.textContaining('desktop invoice changed'), findsOneWidget);
        expect(
          server.transfers,
          isEmpty,
          reason: 'never redirected to the new invoice',
        );
        expect(find.text('Send to the new invoice'), findsOneWidget);
        await _send(tester);
        expect(find.byKey(const Key('sendResult-added')), findsOneWidget);
        expect(server.transfers.single['cartId'], server.cartId);
        expect(server.transfers.single['cartId'], isNot(first));
      },
    );

    testWidgets(
      'no answer from the desktop: "check the desktop", and a retry reuses the SAME item id',
      (tester) async {
        final server = FakeMobileServer()..desktopOutcome = null;
        final cams = _Cams();
        await _start(tester, server, cams);
        await _login(tester);
        await _pair(tester, cams);
        await _scanMilk(tester, cams);
        await _send(tester);
        expect(find.byKey(const Key('sendResult-unconfirmed')), findsOneWidget);
        expect(find.textContaining('Check the desktop screen'), findsOneWidget);
        server.desktopOutcome = 'ADDED';
        await _send(tester);
        expect(find.byKey(const Key('sendResult-added')), findsOneWidget);
        expect(
          server.transfers,
          hasLength(1),
          reason: 'the retry was the same item, not a second one',
        );
      },
    );

    testWidgets(
      'a network interruption while sending retries with the same item id',
      (tester) async {
        final server = FakeMobileServer()..dropSends = 2;
        final cams = _Cams();
        await _start(tester, server, cams);
        await _login(tester);
        await _pair(tester, cams);
        await _scanMilk(tester, cams);
        await _send(tester);
        expect(find.byKey(const Key('sendResult-added')), findsOneWidget);
        expect(server.transfers, hasLength(1));
      },
    );

    testWidgets(
      'the connection ending while sending: told to check the desktop and connect again',
      (tester) async {
        final server = FakeMobileServer();
        final cams = _Cams();
        await _start(tester, server, cams);
        await _login(tester);
        await _pair(tester, cams);
        await _scanMilk(tester, cams);
        server.linkState = 'CLOSED';
        await _send(tester);
        expect(
          find.byKey(const Key('sendResult-connectionLost')),
          findsOneWidget,
        );
        await tester.pageBack();
        await tester.pumpAndSettle();
        await tester.pageBack();
        await tester.pumpAndSettle();
        expect(find.textContaining('Connection ended'), findsOneWidget);
      },
    );

    testWidgets(
      'the server going away shows a retrying banner on the home screen',
      (tester) async {
        final server = FakeMobileServer();
        await _start(tester, server, _Cams());
        await _login(tester);
        expect(find.byKey(const Key('serverOfflineBanner')), findsNothing);
        server.healthOffline = true;
        await tester.pump(const Duration(seconds: 11));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('serverOfflineBanner')), findsOneWidget);
        server.healthOffline = false;
        await tester.pump(const Duration(seconds: 11));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('serverOfflineBanner')), findsNothing);
      },
    );
  });

  group('Arabic, RTL and small screens', () {
    testWidgets('Arabic home is right-to-left and translated', (tester) async {
      await _start(
        tester,
        FakeMobileServer(),
        _Cams(),
        locale: const Locale('ar'),
      );
      await _login(tester);
      expect(find.text('مسح الباركود'), findsOneWidget);
      expect(find.text('الربط مع نقطة البيع'), findsOneWidget);
      expect(
        find.text('يلزم تحديث خادم المتجر'),
        findsOneWidget,
      ); // Product Requests: this (fake) store server is an older version without them
      expect(
        find.text('غير مُعدّ على خادم المتجر'),
        findsOneWidget,
      ); // photo: no AI key on the server
      expect(
        Directionality.of(tester.element(find.byKey(const Key('actionScan')))),
        TextDirection.rtl,
      );
    });

    for (final locale in const [Locale('en'), Locale('ar')]) {
      testWidgets(
        '320 px (${locale.languageCode}): a long cashier name and store name are shown whole, '
        'not cut off (Galaxy A13 observation)',
        (tester) async {
          final server = FakeMobileServer();
          final acc = server.accounts['shini.cashier']!;
          server.accounts['shini.cashier'] = (
            acc.$1,
            acc.$2,
            'Mohammad Al-Khatib',
            'Shini Supermarket Nablus',
          );
          await _start(
            tester,
            server,
            _Cams(),
            locale: locale,
            size: const Size(320, 640),
          );
          await _login(tester);
          expect(tester.takeException(), isNull);
          for (final k in const ['homeHello', 'homeStore']) {
            final p = tester.renderObject<RenderParagraph>(
              find
                  .descendant(
                    of: find.byKey(Key(k)),
                    matching: find.byType(RichText),
                  )
                  .first,
            );
            expect(p.didExceedMaxLines, isFalse, reason: '$k is cut off');
            if (k == 'homeHello') {
              // wider than one line at 320 px: it must wrap, not be cut to one line
              expect(p.size.height, greaterThan(30));
            }
          }
          expect(find.textContaining('Mohammad Al-Khatib'), findsOneWidget);
        },
      );
    }

    for (final locale in const [Locale('en'), Locale('ar')]) {
      testWidgets(
        '320×568 (${locale.languageCode}): setup, sign-in, home and confirmation fit',
        (tester) async {
          final server = FakeMobileServer();
          final cams = _Cams();
          await _start(
            tester,
            server,
            cams,
            saved: false,
            locale: locale,
            size: const Size(320, 568),
          );
          expect(tester.takeException(), isNull);
          await tester.enterText(find.byKey(const Key('serverField')), _server);
          await tester.tap(find.byKey(const Key('serverSave')));
          await tester.pumpAndSettle();
          await _login(tester);
          expect(tester.takeException(), isNull);
          await _pair(tester, cams);
          await _scanMilk(tester, cams);
          expect(tester.takeException(), isNull);
          expect(find.byKey(const Key('confirmSend')), findsOneWidget);
        },
      );
    }
  });

  group('PhoneLink', () {
    test(
      'send checks the desktop first and keeps one id across network retries',
      () async {
        final server = FakeMobileServer();
        final http = ApiHttp(client: server.client(), baseUrl: _server);
        http.token = null;
        // sign in through the fake directly
        final login = await http.post('/auth/login', {
          'username': 'shini.cashier',
          'password': 'Cashier-Pass-1',
        });
        http.token = (login as Map)['token'] as String;
        final link = _fastLink(PosLinkClient(http));
        expect((await link.send(_milk(), 1)).kind, SendKind.notPaired);
        expect(await link.pair('nonsense'), 'NOT_A_PAIRING_CODE');
        expect(
          await link.pair(
            'CLIXSELL-PAIR:1:pairing-0000000000000001:secret-00000000000001',
          ),
          isNull,
        );
        server.dropSends = 1;
        final r = await link.send(_milk(), 2);
        expect(r.kind, SendKind.added);
        expect(server.transfers, hasLength(1));
        expect(server.transfers.single['clientItemId'], r.clientItemId);
        // a retry with the same id is the same item
        await link.send(_milk(), 2, clientItemId: r.clientItemId);
        expect(server.transfers, hasLength(1));
        await link.disconnect();
        expect(link.status, PhoneLinkStatus.none);
        expect(server.disconnects, 1);
        link.dispose();
      },
    );
  });
}
