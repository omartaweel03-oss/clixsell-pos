import 'dart:convert';

import 'package:clixsell_pos/l10n/fx_strings.dart';
import 'package:clixsell_pos/main.dart';
import 'package:clixsell_pos/models/cash_shift.dart';
import 'package:clixsell_pos/models/fx.dart';
import 'package:clixsell_pos/screens/shifts/shift_dialogs.dart';
import 'package:clixsell_pos/services/api_http.dart';
import 'package:clixsell_pos/services/shift_api_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/fake_product_backend.dart';

/// V10 multi-currency, Flutter side: exact conversion, the POS cash dialog with USD / EUR / JOD (rate, source,
/// ILS value, ILS change, unpayable change, underpayment, RATE_CHANGED), the receipt, the shift close per currency,
/// the Store Admin panel (policy, manual rate, deviation confirmation) and Arabic. Rates are test fixtures.

/// Water ₪31.90 + 16% tax = ₪37.00 (id 1).
FakeProductBackend _backend() =>
    FakeProductBackend()..seed(name: 'Water Pack', barcode: '11111111', price: 31.90, quantity: 50, minStock: 1);

Future<void> _login(WidgetTester tester, FakeProductBackend backend, String user, String password, {Locale? locale}) async {
  tester.view.physicalSize = const Size(1440, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ClixSellApp(http: backend.newHttp(), initialLocale: locale));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(const Key('loginUsername')), user);
  await tester.enterText(find.byKey(const Key('loginPassword')), password);
  await tester.tap(find.byKey(const Key('loginButton')));
  await tester.pumpAndSettle();
}

Finder _k(String k) => find.byKey(Key(k));

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.ensureVisible(_k(key));
  await tester.tap(_k(key));
  await tester.pumpAndSettle();
}

String _text(WidgetTester tester, String key) => tester.widget<Text>(_k(key)).data!;

Future<void> _openCash(WidgetTester tester, FakeProductBackend backend, {Locale? locale}) async {
  await _login(tester, backend, 'shini.cashier', 'Cashier-Pass-1', locale: locale);
  await _tap(tester, 'posProduct-1');
  await _tap(tester, 'completeSaleButton');
  expect(_k('cashDialog'), findsOneWidget);
}

void main() {
  group('exact arithmetic (as the backend)', () {
    test('foreign amounts in minor units; JOD has 3 decimals; nothing is rounded', () {
      expect(FxMath.parseMinor('100', 'USD'), 10000);
      expect(FxMath.parseMinor('100,5', 'EUR'), 10050);
      expect(FxMath.parseMinor('٤٠٫٠٢', 'USD'), 4002);
      expect(FxMath.parseMinor('40.125', 'JOD'), 40125);
      for (final v in ['', '0', '-1', '100.001', 'abc', '1.2.3']) {
        expect(FxMath.parseMinor(v, 'USD'), isNull, reason: v);
      }
      expect(FxMath.parseMinor('40.1255', 'JOD'), isNull);
      expect(FxMath.format(40020, 'JOD'), '40.020');
      expect(FxMath.format(-100, 'USD'), '-1.00');
    });
    test('the approved example and rounding down; no overflow beyond 2^53', () {
      expect(FxMath.convertToIls(10000, 3200000, 'USD'), 32000); // 100.00 USD x 3.20 = 320.00 ILS
      expect(FxMath.convertToIls(9999, 3200000, 'USD'), 31996); // 319.968 -> 319.96 (down)
      expect(FxMath.convertToIls(40020, 5000000, 'JOD'), 20010); // 40.020 JOD x 5 = 200.10
      // the backend's bounds: 10^9 minor x 10^7 ppm x 100 = 10^18 > 2^53
      expect(FxMath.convertToIls(1000000000, 10000000, 'USD'), 10000000000);
      expect(FxMath.ppmText(3200000), '3.20');
      expect(FxMath.ppmText(3644500), '3.6445');
    });
  });

  testWidgets('no foreign rate today: the cash dialog is ILS only, as before', (tester) async {
    final backend = _backend();
    await _openCash(tester, backend);
    expect(_k('fxCurrency-ILS'), findsNothing);
    await tester.enterText(_k('cashReceivedField'), '50');
    await tester.pumpAndSettle();
    expect(_text(tester, 'cashChange'), '₪ 13.00');
  });

  testWidgets('USD cash: rate and source shown, ILS value and ILS change, locked on the receipt', (tester) async {
    final backend = _backend();
    final rate = backend.setFxRate('USD', '3.20');
    await _openCash(tester, backend);
    await _tap(tester, 'fxCurrency-USD');
    expect(_text(tester, 'fxRateLine'), '1 USD = 3.20 ILS');
    expect(_text(tester, 'fxRateSource'), contains('Manual rate (Store Admin)'));
    // underpaid: 10 USD = 32.00 < 37.00
    await tester.enterText(_k('cashReceivedField'), '10');
    await tester.pumpAndSettle();
    expect(_text(tester, 'fxConverted'), '₪ 32.00');
    expect(_text(tester, 'cashRemaining'), '₪ 5.00');
    expect(tester.widget<FilledButton>(_k('cashConfirm')).onPressed, isNull);
    // 100.001 USD: not a valid amount (no rounding)
    await tester.enterText(_k('cashReceivedField'), '100.001');
    await tester.pumpAndSettle();
    expect(_k('cashInvalid'), findsOneWidget);
    // 20 USD = 64.00 ILS, change 27.00 ILS
    await tester.enterText(_k('cashReceivedField'), '20');
    await tester.pumpAndSettle();
    expect(_text(tester, 'fxConverted'), '₪ 64.00');
    expect(_text(tester, 'cashChange'), '₪ 27.00');
    await _tap(tester, 'cashConfirm');
    final sale = backend.sales.single;
    expect(sale['status'], 'COMPLETED');
    expect(sale['total'], 37.0); // revenue stays the ILS amount due
    expect((sale['fx'] as Map)['appliedRateId'], rate['appliedRateId']);
    expect(_k('receiptDialog'), findsOneWidget);
    expect(find.text('20.00 USD'), findsOneWidget);
    expect(find.text('1 USD = 3.20 ILS'), findsOneWidget);
    expect(find.text('₪ 27.00'), findsOneWidget);
  });

  testWidgets('change that ILS coins cannot pay is refused, never rounded', (tester) async {
    final backend = _backend()..setFxRate('USD', '3.2345');
    await _openCash(tester, backend);
    await _tap(tester, 'fxCurrency-USD');
    await tester.enterText(_k('cashReceivedField'), '20'); // 64.69 ILS -> change 27.69, unit 0.10
    await tester.pumpAndSettle();
    expect(_text(tester, 'cashChange'), '₪ 27.69');
    expect(_k('fxChangeNotPayable'), findsOneWidget);
    expect(tester.widget<FilledButton>(_k('cashConfirm')).onPressed, isNull);
    expect(backend.sales, isEmpty);
  });

  testWidgets('the rate changed meanwhile: the server refuses, the cashier is told, nothing is recorded', (tester) async {
    final backend = _backend()..setFxRate('USD', '3.20');
    await _openCash(tester, backend);
    await _tap(tester, 'fxCurrency-USD');
    await tester.enterText(_k('cashReceivedField'), '20');
    await tester.pumpAndSettle();
    backend.setFxRate('USD', '3.30'); // a new rate id
    await _tap(tester, 'cashConfirm');
    expect(backend.sales.where((s) => s['status'] == 'COMPLETED'), isEmpty);
    expect(find.textContaining('The exchange rate changed'), findsOneWidget);
  });

  testWidgets('Arabic: the rate and the change in ILS are explained in Arabic', (tester) async {
    final backend = _backend()..setFxRate('JOD', '5.00');
    await _openCash(tester, backend, locale: const Locale('ar'));
    await _tap(tester, 'fxCurrency-JOD');
    expect(_text(tester, 'fxRateLine'), '1 JOD = 5.00 شيكل');
    expect(find.text('الباقي يُعطى دائماً بالشيكل.'), findsOneWidget);
    await tester.enterText(_k('cashReceivedField'), '7.420'); // 37.10 ILS, change 0.10
    await tester.pumpAndSettle();
    expect(_text(tester, 'cashChange'), contains('0.10'));
  });

  testWidgets('closing a shift asks for every foreign currency and sends each count', (tester) async {
    Map<String, dynamic>? sent;
    final client = MockClient((r) async {
      sent = jsonDecode(r.body) as Map<String, dynamic>;
      return http.Response(jsonEncode({..._shiftJson(), 'status': 'CLOSED'}), 200,
          headers: {'content-type': 'application/json'});
    });
    final api = ShiftApiClient(ApiHttp(client: client, baseUrl: 'http://test/api'));
    final shift = CashShift.fromJson(_shiftJson());
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: CloseShiftDialog(api: api, shift: shift))));
    await tester.pumpAndSettle();
    expect(_k('shiftExpected-USD'), findsOneWidget);
    expect(_text(tester, 'shiftExpected-USD'), '70.00 USD');
    await tester.enterText(_k('countedCashField'), '180');
    await tester.tap(_k('closeShiftConfirm'));
    await tester.pumpAndSettle();
    expect(sent, isNull); // the USD count is missing
    await tester.enterText(_k('fxCounted-USD'), '69');
    await tester.tap(_k('closeShiftConfirm'));
    await tester.pumpAndSettle();
    expect(sent, isNull); // a USD difference needs its note
    await tester.enterText(_k('fxNote-USD'), 'One dollar missing');
    await tester.ensureVisible(_k('closeShiftConfirm'));
    await tester.tap(_k('closeShiftConfirm'));
    await tester.pumpAndSettle();
    expect(sent!['countedCash'], 180);
    expect(sent!['foreignCounts'], {
      'USD': {'counted': 69, 'note': 'One dollar missing'},
    });
  });

  testWidgets('Store Admin: accept USD, enter today\'s rate, confirm a large deviation', (tester) async {
    final backend = _backend();
    await _login(tester, backend, 'shini.admin', 'Admin-Pass-1');
    await _tap(tester, 'nav-settings');
    expect(_k('fxSettingsPanel'), findsOneWidget);
    expect(_k('fxProviderNote'), findsOneWidget);
    await _tap(tester, 'fxEditPolicy-USD');
    await _tap(tester, 'fxAccept');
    await _tap(tester, 'fxPolicySave');
    expect(backend.fxPolicies['USD']!['acceptCash'], true);
    await _tap(tester, 'fxManual-USD');
    await tester.enterText(_k('fxManualRate'), '9.99');
    await tester.enterText(_k('fxManualReason'), 'Counter rate');
    await _tap(tester, 'fxManualSave');
    expect(_k('fxDeviationDialog'), findsOneWidget);
    await _tap(tester, 'fxDeviationConfirm');
    expect(_text(tester, 'fxStatus-USD'), contains('1 USD = 9.99 ILS'));
    expect(backend.fxRequests.where((r) => r == 'POST /api/fx/rates/manual').length, 2);
  });

  testWidgets('a cashier never sees the foreign currency settings', (tester) async {
    final backend = _backend();
    await _login(tester, backend, 'shini.cashier', 'Cashier-Pass-1');
    expect(_k('fxSettingsPanel'), findsNothing);
    expect(backend.fxRequests.where((r) => r.contains('/policies')), isEmpty);
  });

  test('FX texts never replace an existing message (e.g. the cash-out limit of a cheque refund payout)', () {
    final f = FxStrings.forLanguage(arabic: false);
    for (final code in ['CASH_OUT_TOO_LARGE', 'DRAWER_INSUFFICIENT', 'SHIFT_REQUIRED', 'SHIFT_CLOSED']) {
      expect(f.forCode(code), isNull, reason: code);
    }
  });
}

Map<String, dynamic> _shiftJson() => {
  'shiftId': 7,
  'drawerId': 1,
  'drawerName': 'Till 1',
  'cashierId': 3,
  'cashierName': 'Cashier',
  'status': 'OPEN',
  'openedAt': '2026-11-29T08:00:00',
  'openingCash': 500.0,
  'cashSales': 0.0,
  'cashSalesCount': 0,
  'cashRefunds': 200.0,
  'cashRefundsCount': 1,
  'cashIn': 0.0,
  'cashOut': 0.0,
  'otherSales': 0.0,
  'otherSalesCount': 0,
  'expectedCash': 180.0,
  'version': 0,
  'foreignChangePaid': 120.0,
  'currencies': [
    {'currency': 'USD', 'openingMinor': 1000, 'expectedMinor': 7000},
  ],
};
