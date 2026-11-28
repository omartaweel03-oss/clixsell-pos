import 'dart:convert';

import 'package:clixsell_pos/main.dart';
import 'package:clixsell_pos/state/cart_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_product_backend.dart';

/// Offline & Sync M1 — Local resilience: a checkout gets ONE request id, kept with the exact body
/// until the backend answers; a lost answer is "not confirmed" (never "failed"), locks the invoice and
/// is retried with the same id (the backend completes it at most once); the unfinished invoice survives
/// a browser refresh; a small indicator shows whether the LOCAL store server answers.

/// Shini (store 1): Milk ₪5 ×24 (id 1), Bread ₪2 ×3 (id 2).
FakeProductBackend _backend() => FakeProductBackend()
  ..seed(name: 'Milk', barcode: '11111111', price: 5, quantity: 24, minStock: 10)
  ..seed(name: 'Bread', barcode: '22222222', price: 2, quantity: 3, minStock: 1, category: 'bakery');

Finder _k(String k) => find.byKey(Key(k));

/// Starts the app (a fresh "browser tab": same browser storage) and logs in.
Future<void> _open(WidgetTester tester, FakeProductBackend backend,
    {Locale? locale, String user = 'shini.cashier', String password = 'Cashier-Pass-1'}) async {
  tester.view.physicalSize = const Size(1440, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(const SizedBox()); // a reload: the previous app is gone
  await tester.pumpWidget(ClixSellApp(http: backend.newHttp(), initialLocale: locale));
  await tester.pumpAndSettle();
  await tester.enterText(_k('loginUsername'), user);
  await tester.enterText(_k('loginPassword'), password);
  await tester.tap(_k('loginButton'));
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.ensureVisible(_k(key));
  await tester.tap(_k(key));
  await tester.pumpAndSettle();
}

String _qty(WidgetTester tester, String id) => tester.widget<Text>(_k('qty-$id')).data!;

/// 2 × Milk + 1 × Bread by card (no cash dialog), then Complete Sale.
Future<void> _cardCheckout(WidgetTester tester) async {
  await _tap(tester, 'posProduct-1');
  await _tap(tester, 'posProduct-1');
  await _tap(tester, 'posProduct-2');
  await _tap(tester, 'pay-card');
  await _tap(tester, 'completeSaleButton');
}

List<Map<String, dynamic>> _completed(FakeProductBackend b) =>
    [for (final s in b.sales) if (s['status'] == 'COMPLETED') s];

Future<String?> _stored() async {
  final prefs = await SharedPreferences.getInstance();
  final keys = prefs.getKeys().where((k) => k.startsWith('clixsell.pos.cart.'));
  return keys.isEmpty ? null : prefs.getString(keys.single);
}

void main() {
  testWidgets('answer lost AFTER the sale was saved: "not confirmed" (not failed), invoice locked, '
      'retry with the same id returns the same sale — recorded once', (tester) async {
    final backend = _backend()..loseSaleResponses = 1;
    await _open(tester, backend);
    await _cardCheckout(tester);

    expect(_completed(backend), hasLength(1), reason: 'the server did record it');
    expect(_k('uncertainCheckoutBanner'), findsOneWidget);
    expect(find.text('The sale was not confirmed'), findsOneWidget);
    expect(find.textContaining('MAY already be recorded'), findsWidgets);
    expect(find.textContaining('failed'), findsNothing);
    expect(_k('receiptDialog'), findsNothing);
    // locked: adding does not change the invoice
    await _tap(tester, 'posProduct-1');
    expect(_qty(tester, '1'), '2');
    expect(find.textContaining('Finish the pending checkout first'), findsOneWidget);

    await _tap(tester, 'retryCheckoutButton');
    expect(_k('receiptDialog'), findsOneWidget);
    expect(_completed(backend), hasLength(1), reason: 'the retry did not sell again');
    final ids = backend.checkoutBodies.map((b) => b['clientRequestId']).toList();
    expect(ids, hasLength(2));
    expect(ids.toSet(), hasLength(1), reason: 'the same request id both times');
    expect(jsonEncode(backend.checkoutBodies[0]), jsonEncode(backend.checkoutBodies[1]),
        reason: 'the retry repeats the exact same body');
    expect(backend.rows.firstWhere((r) => r['productId'] == 1)['quantity'], 22, reason: 'stock taken once');
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(_k('uncertainCheckoutBanner'), findsNothing);
    expect(await _stored(), isNull, reason: 'nothing left to restore after success');
  });

  testWidgets('no answer because the request never reached the server: still "not confirmed"; '
      'the retry completes it once', (tester) async {
    final backend = _backend()..dropSalesBeforeServer = 2;
    await _open(tester, backend);
    await _cardCheckout(tester);
    expect(_k('uncertainCheckoutBanner'), findsOneWidget);
    expect(_completed(backend), isEmpty);
    await _tap(tester, 'retryCheckoutButton'); // still unreachable
    expect(_k('uncertainCheckoutBanner'), findsOneWidget);
    expect(find.textContaining('NOT reported as failed'), findsOneWidget);
    await _tap(tester, 'retryCheckoutButton');
    expect(_k('receiptDialog'), findsOneWidget);
    expect(_completed(backend), hasLength(1));
    expect(backend.checkoutBodies, hasLength(1));
  });

  testWidgets('browser refresh while the outcome is unknown: the invoice and the SAME request come back; '
      'the retry gives the original sale, never a second one', (tester) async {
    final backend = _backend()..loseSaleResponses = 1;
    await _open(tester, backend);
    await _cardCheckout(tester);
    final firstId = backend.checkoutBodies.single['clientRequestId'];
    expect(_k('uncertainCheckoutBanner'), findsOneWidget);

    await _open(tester, backend); // reload + log in again
    expect(find.textContaining('Your unfinished invoice was restored'), findsOneWidget);
    expect(_k('uncertainCheckoutBanner'), findsOneWidget);
    expect(_qty(tester, '1'), '2');
    expect(_qty(tester, '2'), '1');
    await _tap(tester, 'retryCheckoutButton');
    expect(_k('receiptDialog'), findsOneWidget);
    expect(_completed(backend), hasLength(1));
    expect(backend.checkoutBodies.last['clientRequestId'], firstId);
    expect(await _stored(), isNull);
  });

  testWidgets('an unfinished invoice survives a refresh; an explicit cancel removes it', (tester) async {
    final backend = _backend();
    await _open(tester, backend);
    await _tap(tester, 'posProduct-1');
    await _tap(tester, 'posProduct-2');
    await _open(tester, backend);
    expect(find.textContaining('Your unfinished invoice was restored (products: 2)'), findsOneWidget);
    expect(_qty(tester, '1'), '1');
    expect(_k('uncertainCheckoutBanner'), findsNothing, reason: 'nothing was sent: no uncertain checkout');

    await _tap(tester, 'cancelInvoiceButton');
    await _tap(tester, 'confirmActionButton');
    expect(await _stored(), isNull);
    await _open(tester, backend);
    expect(find.textContaining('restored'), findsNothing);
    expect(_k('qty-1'), findsNothing);
  });

  testWidgets('a refusal from the server is a real answer: nothing recorded, invoice editable, '
      'the next checkout uses a new id', (tester) async {
    final backend = _backend();
    await _open(tester, backend);
    await _tap(tester, 'posProduct-2');
    await _tap(tester, 'posProduct-2');
    backend.rows.firstWhere((r) => r['productId'] == 2)['quantity'] = 1; // sold elsewhere meanwhile
    await _tap(tester, 'pay-card');
    await _tap(tester, 'completeSaleButton');
    expect(_k('uncertainCheckoutBanner'), findsNothing);
    expect(_completed(backend), isEmpty);
    await tester.tap(find.text('Close').last);
    await tester.pumpAndSettle();
    await _tap(tester, 'dec-2'); // editable again
    expect(_qty(tester, '2'), '1');
    await _tap(tester, 'completeSaleButton');
    expect(_completed(backend), hasLength(1));
    final ids = backend.checkoutBodies.map((b) => b['clientRequestId']).toList();
    expect(ids, hasLength(2));
    expect(ids[0], isNot(ids[1]));
  });

  testWidgets('discarding an uncertain checkout asks first and warns it may already be recorded', (tester) async {
    final backend = _backend()..loseSaleResponses = 1;
    await _open(tester, backend);
    await _cardCheckout(tester);
    await _tap(tester, 'discardUncertainButton');
    expect(find.textContaining('may already be recorded on the store server'), findsOneWidget);
    await _tap(tester, 'confirmActionButton');
    expect(_k('uncertainCheckoutBanner'), findsNothing);
    expect(_k('qty-1'), findsNothing);
    expect(await _stored(), isNull);
    expect(_completed(backend), hasLength(1), reason: 'nothing is cancelled on the server');
  });

  testWidgets('the saved invoice holds no password and no login token', (tester) async {
    final backend = _backend()..loseSaleResponses = 1;
    await _open(tester, backend);
    await _cardCheckout(tester);
    final raw = await _stored();
    expect(raw, isNotNull);
    final tokens = backend.activeTokens;
    expect(tokens, isNotEmpty);
    for (final t in tokens) {
      expect(raw!.contains(t), isFalse);
    }
    expect(raw!.contains('Cashier-Pass-1'), isFalse);
    expect(raw.toLowerCase().contains('bearer'), isFalse);
    expect(raw.toLowerCase().contains('token'), isFalse);
    expect(raw.toLowerCase().contains('password'), isFalse);
  });

  testWidgets('each user and store has its own saved invoice', (tester) async {
    final backend = _backend();
    await _open(tester, backend);
    await _tap(tester, 'posProduct-1');
    await _open(tester, backend, user: 'shini.admin', password: 'Admin-Pass-1');
    await _tap(tester, 'nav-pos');
    expect(find.textContaining('restored'), findsNothing);
    expect(_k('qty-1'), findsNothing);
    expect(SharedPreferencesCartStorage(storeId: 1, userId: 3).key,
        isNot(SharedPreferencesCartStorage(storeId: 2, userId: 3).key));
  });

  testWidgets('connection indicator: the LOCAL store server — connected, unreachable, checkout not confirmed',
      (tester) async {
    final backend = _backend();
    await _open(tester, backend);
    expect(find.text('Store server connected'), findsOneWidget);
    expect(find.textContaining('internet'), findsNothing);
    expect(find.textContaining('cloud'), findsNothing);
    backend.healthy = false;
    await tester.pump(const Duration(seconds: 11));
    await tester.pumpAndSettle();
    expect(find.text('Store server unreachable'), findsOneWidget);
    backend.healthy = true;
    backend.loseSaleResponses = 1;
    await _cardCheckout(tester);
    expect(find.text('Checkout not confirmed'), findsOneWidget);
  });

  testWidgets('Arabic: not-confirmed banner, retry and indicator', (tester) async {
    final backend = _backend()..loseSaleResponses = 1;
    await _open(tester, backend, locale: const Locale('ar'));
    await _cardCheckout(tester);
    expect(find.text('لم يتم تأكيد عملية البيع'), findsOneWidget);
    expect(find.text('إعادة محاولة الدفع'), findsOneWidget);
    expect(find.text('الدفع غير مؤكَّد'), findsOneWidget);
    await _tap(tester, 'retryCheckoutButton');
    expect(_k('receiptDialog'), findsOneWidget);
    expect(_completed(backend), hasLength(1));
  });

  testWidgets('regression: settings arriving before the products never wipe the saved invoice', (tester) async {
    final backend = _backend();
    await _open(tester, backend);
    await _tap(tester, 'posProduct-1');
    await _tap(tester, 'posProduct-1');
    expect(await _stored(), isNotNull);
    // reload while the products cannot be loaded: the store settings still arrive first
    backend.productsUnavailable = true;
    await _open(tester, backend);
    expect(await _stored(), isNotNull, reason: 'the early settings update must not store the empty cart over it');
    backend.productsUnavailable = false;
    await _tap(tester, 'nav-products');
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    await _tap(tester, 'nav-pos');
    expect(_qty(tester, '1'), '2');
  });

  testWidgets('cash: tendered 50 for 12.00, answer lost, refresh, retry — the receipt shows the original change '
      '38.00, one sale, one payment', (tester) async {
    final backend = _backend()..loseSaleResponses = 1;
    await _open(tester, backend);
    await _tap(tester, 'posProduct-1');
    await _tap(tester, 'posProduct-1');
    await _tap(tester, 'posProduct-2'); // 5 + 5 + 2 = 12.00 (no tax in this store)
    await _tap(tester, 'completeSaleButton'); // cash is the default
    await tester.enterText(_k('cashReceivedField'), '50');
    await tester.pumpAndSettle();
    await _tap(tester, 'cashConfirm');
    expect(_k('uncertainCheckoutBanner'), findsOneWidget);
    expect(_completed(backend), hasLength(1));

    await _open(tester, backend); // refresh: the same pending checkout comes back
    expect(_k('uncertainCheckoutBanner'), findsOneWidget);
    await _tap(tester, 'retryCheckoutButton'); // no cash dialog again: the stored request is resent
    expect(_k('cashDialog'), findsNothing);
    expect(_k('receiptDialog'), findsOneWidget);
    final total = _completed(backend).single['total'] as double;
    final change = (5000 - (total * 100).round()) / 100;
    expect(find.textContaining(change.toStringAsFixed(2)), findsWidgets);
    expect(backend.checkoutBodies, hasLength(2));
    expect(backend.checkoutBodies.map((b) => b['cashReceived']).toSet(), {50.0},
        reason: 'the amount handed over is resent unchanged');
    expect(jsonEncode(backend.checkoutBodies[0]), jsonEncode(backend.checkoutBodies[1]));
    expect(_completed(backend), hasLength(1));
  });
}
